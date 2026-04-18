const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Reader = std.Io.Reader;
const ArrayList = std.ArrayList;
const Lexer = @import("lexer.zig");
const Token = Lexer.Token;

pub const Node = union(enum) {
    token: Token,
    list: []Node,

    fn print(self: Node) void {
        switch (self) {
            .token => std.debug.print("{f} ", .{self.token.lexeme}),
            .list => |list| {
                std.debug.print(" (", .{});
                for (list) |node| {
                    node.print();
                }
                std.debug.print(") ", .{});
            },
        }
    }
};

pub const Parser = @This();
arena: std.heap.ArenaAllocator,
lexer: Lexer,

pub fn init(allocator: Allocator, reader: *Reader) Parser {
    return Parser{
        .arena = .init(allocator),
        .lexer = Lexer.init(allocator, reader),
    };
}

pub fn deinit(self: *Parser) void {
    self.lexer.deinit();
    self.arena.deinit();
}

pub fn parse(self: *Parser) !Node {
    var list: ArrayList(Node) = .empty;
    errdefer list.deinit(self.arena.allocator());

    while (self.lexer.nextToken()) |token| {
        switch (token.lexeme) {
            .eof, .rparan => break,
            .lparan => {
                const sub_list = try self.parse();
                try list.append(self.arena.allocator(), sub_list);
            },
            else => try list.append(self.arena.allocator(), .{ .token = token }),
        }
    } else |err| return err;

    return .{ .list = try list.toOwnedSlice(self.arena.allocator()) };
}

test "parse" {
    const input =
        \\ (define x 10)
        \\ ( + 2 3 )
        \\ (if (< x 11)
        \\     (call-some-func x)
        \\     (call-some-other-func x))
    ;
    var reader: Reader = .fixed(input);
    var parser = Parser.init(std.testing.allocator, &reader);
    defer parser.deinit();
    const result = try parser.parse();
    result.print();
}

test "lower number" {
    const input = "42";
    var reader: Reader = .fixed(input);
    var parser = Parser.init(std.testing.allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();
    const expr = try parser.lower(node);
    try std.testing.expectEqual(@as(Expr, .{ .number = 42 }), expr);
}

test "lower symbol" {
    const input = "x";
    var reader: Reader = .fixed(input);
    var parser = Parser.init(std.testing.allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();
    const expr = try parser.lower(node);
    try std.testing.expectEqualDeep(@as(Expr, .{ .symbol = "x" }), expr);
}

test "lower bools" {
    const input = "true";
    var reader: Reader = .fixed(input);
    var parser = Parser.init(std.testing.allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();
    const expr = try parser.lower(node);
    try std.testing.expect(expr == .bool);
    try std.testing.expectEqual(true, expr.bool);
}

test "lower apply" {
    const input = "(+ 2 3)";
    var reader: Reader = .fixed(input);
    var parser = Parser.init(std.testing.allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();
    const expr = try parser.lower(node);
    try std.testing.expect(expr == .call);
    try std.testing.expectEqualStrings("+", expr.call.func.symbol);
    try std.testing.expectEqual(@as(usize, 2), expr.call.args.len);
    try std.testing.expectEqual(@as(u64, 2), expr.call.args[0].number);
    try std.testing.expectEqual(@as(u64, 3), expr.call.args[1].number);
}

test "lower define" {
    const input = "(define x 10)";
    var reader: Reader = .fixed(input);
    var parser = Parser.init(std.testing.allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();
    const expr = try parser.lower(node);
    try std.testing.expect(expr == .define);
    try std.testing.expectEqualStrings("x", expr.define.symbol);
    try std.testing.expectEqual(@as(u64, 10), expr.define.value.number);
}

test "lower if" {
    const input = "(if x 1 2)";
    var reader: Reader = .fixed(input);
    var parser = Parser.init(std.testing.allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();
    const expr = try parser.lower(node);
    try std.testing.expect(expr == .@"if");
    try std.testing.expect(expr.@"if".cond.* == .symbol);
    try std.testing.expectEqual(@as(u64, 1), expr.@"if".then.number);
    try std.testing.expectEqual(@as(u64, 2), expr.@"if".@"else".number);
}

pub const ExprTag = enum { number, symbol, bool, nil, define, @"if", call, lambda };

pub const Expr = union(ExprTag) {
    number: u64,
    symbol: []const u8,
    bool: bool,
    nil,

    define: DefineExpr,
    @"if": IfExpr,
    call: CallExpr,
    lambda: LambdaExpr,

    pub const DefineExpr = struct {
        symbol: []const u8,
        value: *Expr,
    };

    pub const IfExpr = struct {
        cond: *Expr,
        then: *Expr,
        @"else": *Expr,
    };

    pub const CallExpr = struct {
        func: *Expr,
        args: []*Expr,
    };

    pub const LambdaExpr = struct {
        params: [][]const u8,
        body: []*Expr,
    };
};

const LowerError = error{
    UnsupportedString,
    InvalidDefine,
    InvalidIf,
    InvalidLambda,
};

pub fn lower(self: *Parser, node: Node) (LowerError || error{OutOfMemory})!Expr {
    return switch (node) {
        .token => |t| switch (t.lexeme) {
            .number => |n| .{ .number = n },
            .symbol => |s| blk: {
                if (std.mem.eql(u8, s, "true")) break :blk .{ .bool = true };
                if (std.mem.eql(u8, s, "false")) break :blk .{ .bool = false };
                break :blk .{ .symbol = s };
            },
            .string => return LowerError.UnsupportedString,
            else => .{ .nil = {} },
        },
        .list => |list| try self.lowerList(list),
    };
}

fn lowerList(self: *Parser, list: []Node) (LowerError || error{OutOfMemory})!Expr {
    if (list.len == 0) return .{ .nil = {} };

    // try special forms first
    if (try self.lowerSpecialForm(list)) |expr| return expr;

    // otherwise: function call
    return try self.lowerCall(list);
}

fn lowerSpecialForm(self: *Parser, list: []Node) (LowerError || error{OutOfMemory})!?Expr {
    const head = list[0];

    if (head != .token) return null;
    if (head.token.lexeme != .symbol) return null;

    const s = head.token.lexeme.symbol;

    if (std.mem.eql(u8, s, "define")) {
        return try self.lowerDefine(list);
    }
    if (std.mem.eql(u8, s, "if")) {
        return try self.lowerIf(list);
    }
    if (std.mem.eql(u8, s, "lambda")) {
        return try self.lowerLambda(list);
    }

    return null;
}

fn lowerDefine(self: *Parser, list: []Node) (LowerError || error{OutOfMemory})!Expr {
    const alloc = self.arena.allocator();

    if (list.len < 3) return LowerError.InvalidDefine;
    const name_node = list[1];

    // case 1: (define x value)
    if (name_node == .token and name_node.token.lexeme == .symbol) {
        if (list.len != 3) return LowerError.InvalidDefine;
        const name = name_node.token.lexeme.symbol;

        const value_ptr = try alloc.create(Expr);
        value_ptr.* = try self.lower(list[2]);

        return .{ .define = .{
            .symbol = name,
            .value = value_ptr,
        } };
    }

    // case 2: (define (f x) body) → desugar
    if (name_node == .list) {
        const fn_list = name_node.list;
        if (fn_list.len == 0) return LowerError.InvalidDefine;

        const fn_name_node = fn_list[0];
        if (fn_name_node != .token or fn_name_node.token.lexeme != .symbol) {
            return LowerError.InvalidDefine;
        }
        const fn_name = fn_name_node.token.lexeme.symbol;

        const params = try alloc.alloc([]const u8, fn_list.len - 1);
        for (fn_list[1..], 0..) |p, i| {
            if (p != .token or p.token.lexeme != .symbol) {
                return LowerError.InvalidDefine;
            }
            params[i] = p.token.lexeme.symbol;
        }

        const body_nodes = list[2..];
        const body = try alloc.alloc(*Expr, body_nodes.len);
        for (body_nodes, 0..) |body_node, i| {
            body[i] = try alloc.create(Expr);
            body[i].* = try self.lower(body_node);
        }

        const lambda_ptr = try alloc.create(Expr);
        lambda_ptr.* = .{ .lambda = .{
            .params = params,
            .body = body,
        } };

        return .{ .define = .{
            .symbol = fn_name,
            .value = lambda_ptr,
        } };
    }

    return LowerError.InvalidDefine;
}

fn lowerCall(self: *Parser, list: []Node) (LowerError || error{OutOfMemory})!Expr {
    if (list.len == 1) return try self.lower(list[0]);

    const alloc = self.arena.allocator();

    const fn_expr = try self.lower(list[0]);
    const fn_ptr = try alloc.create(Expr);
    fn_ptr.* = fn_expr;

    const args = list[1..];
    const arg_exprs = try alloc.alloc(*Expr, args.len);

    for (args, 0..) |arg, i| {
        arg_exprs[i] = try alloc.create(Expr);
        arg_exprs[i].* = try self.lower(arg);
    }

    return .{ .call = .{
        .func = fn_ptr,
        .args = arg_exprs,
    } };
}

fn lowerIf(self: *Parser, list: []Node) (LowerError || error{OutOfMemory})!Expr {
    // (if cond then else?)
    if (list.len < 3 or list.len > 4) return LowerError.InvalidIf;

    const alloc = self.arena.allocator();

    // allocate nodes first (consistent with your style)
    const cond_ptr = try alloc.create(Expr);
    const then_ptr = try alloc.create(Expr);
    const else_ptr = try alloc.create(Expr);

    // lower expressions
    cond_ptr.* = try self.lower(list[1]);
    then_ptr.* = try self.lower(list[2]);

    // optional else branch
    if (list.len == 4) {
        else_ptr.* = try self.lower(list[3]);
    } else {
        else_ptr.* = .{ .nil = {} };
    }

    return .{ .@"if" = .{
        .cond = cond_ptr,
        .then = then_ptr,
        .@"else" = else_ptr,
    } };
}

fn lowerLambda(self: *Parser, list: []Node) (LowerError || error{OutOfMemory})!Expr {
    if (list.len < 3) return LowerError.InvalidLambda;
    if (list[1] != .list) return LowerError.InvalidLambda;

    const alloc = self.arena.allocator();
    const param_nodes = list[1].list;
    const params = try alloc.alloc([]const u8, param_nodes.len);
    for (param_nodes, 0..) |param_node, i| {
        if (param_node != .token or param_node.token.lexeme != .symbol) {
            return LowerError.InvalidLambda;
        }
        params[i] = param_node.token.lexeme.symbol;
    }

    const body_nodes = list[2..];
    const body = try alloc.alloc(*Expr, body_nodes.len);
    for (body_nodes, 0..) |body_node, i| {
        body[i] = try alloc.create(Expr);
        body[i].* = try self.lower(body_node);
    }

    return .{ .lambda = .{
        .params = params,
        .body = body,
    } };
}

test "lower lambda" {
    const input = "(lambda (x y) (+ x y) x)";
    var reader: Reader = .fixed(input);
    var parser = Parser.init(std.testing.allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();
    const expr = try parser.lower(node);
    try std.testing.expect(expr == .lambda);
    try std.testing.expectEqual(@as(usize, 2), expr.lambda.params.len);
    try std.testing.expectEqualStrings("x", expr.lambda.params[0]);
    try std.testing.expectEqualStrings("y", expr.lambda.params[1]);
    try std.testing.expectEqual(@as(usize, 2), expr.lambda.body.len);
}

test "lower define function desugars to lambda" {
    const input = "(define (add2 x y) (+ x y))";
    var reader: Reader = .fixed(input);
    var parser = Parser.init(std.testing.allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();
    const expr = try parser.lower(node);
    try std.testing.expect(expr == .define);
    try std.testing.expectEqualStrings("add2", expr.define.symbol);
    try std.testing.expect(expr.define.value.* == .lambda);
    try std.testing.expectEqual(@as(usize, 2), expr.define.value.lambda.params.len);
    try std.testing.expectEqualStrings("x", expr.define.value.lambda.params[0]);
    try std.testing.expectEqualStrings("y", expr.define.value.lambda.params[1]);
}

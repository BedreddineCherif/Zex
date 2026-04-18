const std = @import("std");
const Arena = std.heap.ArenaAllocator;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const ArrayList = std.ArrayList;

const vm = @import("vm");
const isa = vm.isa;
const Instr = isa.Instr;
const Opcode = isa.Opcode;

const parser_mod = @import("parser.zig");
const Parser = parser_mod.Parser;
const Expr = parser_mod.Expr;
const Node = parser_mod.Node;

const SymbolTable = @import("symbol_table.zig").SymbolTable;

pub const Codegen = @This();

arena: Arena,
symbol_table: *SymbolTable,
writer: *Writer,
label_counter: usize = 0,
globals: ArrayList(GlobalDef) = .empty,
functions: ArrayList(FunctionDef) = .empty,
active_params: ?[][]const u8 = null,

const GlobalDef = struct {
    name: []const u8,
    value: u64,
};

const FunctionDef = struct {
    name: []const u8,
    label: []const u8,
    lambda: Expr.LambdaExpr,
};

const result_reg: u8 = 3; // a0
const scratch_start: u8 = 11; // t0
const env_reg: u8 = 4; // a1 (reserved for closure/env pointer)
const arg_base_reg: u8 = 5; // a2+

pub fn init(allocator: Allocator, writer: *Writer, symbol_table: *SymbolTable) Codegen {
    return .{
        .arena = .init(allocator),
        .writer = writer,
        .symbol_table = symbol_table,
    };
}

pub fn deinit(self: *Codegen) void {
    self.globals.deinit(self.arena.allocator());
    self.functions.deinit(self.arena.allocator());
    self.arena.deinit();
}

pub fn emitInstr(self: *Codegen, comptime op: Opcode, payload: @FieldType(Instr, @tagName(op))) !void {
    if (@TypeOf(payload) == void) {
        _ = try self.writer.write(@tagName(op));
        try self.writer.writeByte('\n');
        return;
    }
    _ = try self.writer.write(@tagName(op) ++ " ");

    try self.writer.print(switch (@TypeOf(payload)) {
        isa.Immediate => "r{[dst_reg]}, {[imm_val]}",
        isa.Register => "r{[dst_reg]}, r{[lhs_reg]}, r{[rhs_reg]}",
        isa.Unary => "r{[reg]}",
        isa.Address => "r{[reg]}, [r{[base_reg]}, {[offset]}]",
        else => @compileError("Unsupported payload type: " ++ @typeName(@TypeOf(payload))),
    }, payload);

    try self.writer.writeByte('\n');
    try self.writer.flush();
}

pub fn genProgram(self: *Codegen, parser: *Parser, nodes: []Node) anyerror!void {
    var runtime_exprs: ArrayList(Expr) = .empty;
    defer runtime_exprs.deinit(self.arena.allocator());

    for (nodes) |node| {
        const expr = try parser.lower(node);
        if (expr == .define) {
            if (expr.define.value.* == .lambda) {
                _ = try self.symbol_table.defineGlobal(expr.define.symbol);
                const label = try std.fmt.allocPrint(self.arena.allocator(), "__fn_{s}", .{expr.define.symbol});
                try self.functions.append(self.arena.allocator(), .{
                    .name = expr.define.symbol,
                    .label = label,
                    .lambda = expr.define.value.lambda,
                });
            } else {
                const value = try self.evalConstExpr(expr.define.value.*);
                _ = try self.symbol_table.defineGlobal(expr.define.symbol);
                try self.globals.append(self.arena.allocator(), .{
                    .name = expr.define.symbol,
                    .value = value,
                });
            }
            continue;
        }
        try runtime_exprs.append(self.arena.allocator(), expr);
    }

    _ = try self.writer.write("global entry\n");
    for (self.globals.items) |global| {
        try self.writer.print("{s}: dw {d}\n", .{ global.name, global.value });
    }

    _ = try self.writer.write("entry:\n");
    for (runtime_exprs.items) |expr| {
        try self.emitExpr(expr, result_reg, scratch_start);
    }
    try self.emitInstr(.hlt, {});

    for (self.functions.items) |fn_def| {
        _ = fn_def.name;
        try self.emitLabel(fn_def.label);
        const prev_params = self.active_params;
        self.active_params = fn_def.lambda.params;
        defer self.active_params = prev_params;
        for (fn_def.lambda.body) |body_expr| {
            try self.emitExpr(body_expr.*, result_reg, scratch_start);
        }
        try self.emitInstr(.ret, {});
    }
}

fn emitExpr(self: *Codegen, expr: Expr, dst_reg: u8, scratch_reg: u8) anyerror!void {
    switch (expr) {
        .number => |n| try self.emitInstr(.li, .{ .dst_reg = dst_reg, .imm_val = n }),
        .bool => |b| try self.emitInstr(.li, .{ .dst_reg = dst_reg, .imm_val = if (b) 1 else 0 }),
        .nil => try self.emitInstr(.li, .{ .dst_reg = dst_reg, .imm_val = 0 }),
        .symbol => |name| try self.emitSymbolLoad(dst_reg, name),
        .define => |def| {
            const value = try self.evalConstExpr(def.value.*);
            try self.emitInstr(.li, .{ .dst_reg = dst_reg, .imm_val = value });
            try self.emitGlobalStore(dst_reg, def.symbol);
        },
        .@"if" => |if_expr| try self.emitIfExpr(if_expr, dst_reg, scratch_reg),
        .call => |call| try self.emitCallExpr(call, dst_reg, scratch_reg),
        .lambda => return error.UnsupportedLambdaExpr,
    }
}

fn emitCallExpr(self: *Codegen, call: Expr.CallExpr, dst_reg: u8, scratch_reg: u8) anyerror!void {
    if (call.func.* == .lambda) {
        const label = try self.registerAnonFunction(call.func.lambda);
        return self.emitCallToLabel(label, call.args, dst_reg, scratch_reg);
    }
    if (call.func.* != .symbol) return error.UnsupportedFunctionExpression;
    const op = call.func.symbol;

    if (std.mem.eql(u8, op, "+")) return self.emitNaryOp(.add, call, dst_reg, scratch_reg);
    if (std.mem.eql(u8, op, "-")) return self.emitNarySub(call, dst_reg, scratch_reg);
    if (std.mem.eql(u8, op, "*")) return self.emitNaryOp(.mul, call, dst_reg, scratch_reg);
    if (std.mem.eql(u8, op, "and")) return self.emitNaryOp(.@"and", call, dst_reg, scratch_reg);
    if (std.mem.eql(u8, op, "or")) return self.emitNaryOp(.@"or", call, dst_reg, scratch_reg);
    if (std.mem.eql(u8, op, "xor")) return self.emitNaryOp(.xor, call, dst_reg, scratch_reg);
    if (std.mem.eql(u8, op, "<")) return self.emitComparison(call, dst_reg, scratch_reg, .jlt);
    if (std.mem.eql(u8, op, "<=")) return self.emitComparison(call, dst_reg, scratch_reg, .jle);
    if (std.mem.eql(u8, op, ">")) return self.emitComparison(call, dst_reg, scratch_reg, .jgt);
    if (std.mem.eql(u8, op, ">=")) return self.emitComparison(call, dst_reg, scratch_reg, .jge);
    if (std.mem.eql(u8, op, "=")) return self.emitComparison(call, dst_reg, scratch_reg, .jeq);

    return self.emitFunctionCall(op, call, dst_reg, scratch_reg);
}

fn emitFunctionCall(
    self: *Codegen,
    name: []const u8,
    call: Expr.CallExpr,
    dst_reg: u8,
    scratch_reg: u8,
) anyerror!void {
    const fn_label = self.resolveFunctionLabel(name) orelse return error.UnsupportedBuiltin;
    return self.emitCallToLabel(fn_label, call.args, dst_reg, scratch_reg);
}

fn emitCallToLabel(
    self: *Codegen,
    fn_label: []const u8,
    args: []*Expr,
    dst_reg: u8,
    scratch_reg: u8,
) anyerror!void {
    _ = scratch_reg;
    try self.emitInstr(.li, .{ .dst_reg = env_reg, .imm_val = 0 });
    if (args.len > 8) return error.InvalidArity;
    for (args, 0..) |arg, i| {
        try self.emitExpr(arg.*, arg_base_reg + @as(u8, @intCast(i)), scratch_start + 4 + @as(u8, @intCast(i)));
    }
    try self.writer.print("call {s}\n", .{fn_label});
    if (dst_reg != result_reg) {
        try self.emitInstr(.add, .{ .dst_reg = dst_reg, .lhs_reg = result_reg, .rhs_reg = 0 });
    }
}

fn emitNaryOp(
    self: *Codegen,
    comptime op: Opcode,
    call: Expr.CallExpr,
    dst_reg: u8,
    scratch_reg: u8,
) anyerror!void {
    if (call.args.len == 0) return error.InvalidArity;
    if (call.args.len == 1) return self.emitExpr(call.args[0].*, dst_reg, scratch_reg + 2);

    const acc_reg = scratch_reg;
    const rhs_reg = scratch_reg + 1;

    try self.emitExpr(call.args[0].*, acc_reg, scratch_reg + 2);
    for (call.args[1..]) |arg| {
        try self.emitExpr(arg.*, rhs_reg, scratch_reg + 4);
        try self.emitInstr(op, .{
            .dst_reg = acc_reg,
            .lhs_reg = acc_reg,
            .rhs_reg = rhs_reg,
        });
    }
    try self.emitInstr(.add, .{
        .dst_reg = dst_reg,
        .lhs_reg = acc_reg,
        .rhs_reg = 0,
    });
}

fn emitNarySub(self: *Codegen, call: Expr.CallExpr, dst_reg: u8, scratch_reg: u8) anyerror!void {
    if (call.args.len == 0) return error.InvalidArity;

    const acc_reg = scratch_reg;
    const rhs_reg = scratch_reg + 1;

    if (call.args.len == 1) {
        try self.emitInstr(.li, .{ .dst_reg = acc_reg, .imm_val = 0 });
        try self.emitExpr(call.args[0].*, rhs_reg, scratch_reg + 4);
        try self.emitInstr(.sub, .{
            .dst_reg = acc_reg,
            .lhs_reg = acc_reg,
            .rhs_reg = rhs_reg,
        });
        try self.emitInstr(.add, .{
            .dst_reg = dst_reg,
            .lhs_reg = acc_reg,
            .rhs_reg = 0,
        });
        return;
    }

    try self.emitExpr(call.args[0].*, acc_reg, scratch_reg + 2);
    for (call.args[1..]) |arg| {
        try self.emitExpr(arg.*, rhs_reg, scratch_reg + 4);
        try self.emitInstr(.sub, .{
            .dst_reg = acc_reg,
            .lhs_reg = acc_reg,
            .rhs_reg = rhs_reg,
        });
    }
    try self.emitInstr(.add, .{
        .dst_reg = dst_reg,
        .lhs_reg = acc_reg,
        .rhs_reg = 0,
    });
}

fn emitComparison(
    self: *Codegen,
    call: Expr.CallExpr,
    dst_reg: u8,
    scratch_reg: u8,
    comptime cond_opcode: Opcode,
) anyerror!void {
    if (call.args.len != 2) return error.InvalidArity;

    const lhs_reg = scratch_reg;
    const rhs_reg = scratch_reg + 1;
    const cmp_dst = scratch_reg + 2;

    try self.emitExpr(call.args[0].*, lhs_reg, scratch_reg + 3);
    try self.emitExpr(call.args[1].*, rhs_reg, scratch_reg + 5);
    try self.emitInstr(.cmp, .{
        .dst_reg = cmp_dst,
        .lhs_reg = lhs_reg,
        .rhs_reg = rhs_reg,
    });
    try self.emitInstr(.li, .{ .dst_reg = dst_reg, .imm_val = 0 });

    const true_label = try self.nextLabel("cmp_true");
    const end_label = try self.nextLabel("cmp_end");
    try self.emitJumpToLabel(cond_opcode, true_label);
    try self.emitJumpToLabel(.jmp, end_label);
    try self.emitLabel(true_label);
    try self.emitInstr(.li, .{ .dst_reg = dst_reg, .imm_val = 1 });
    try self.emitLabel(end_label);
}

fn emitIfExpr(self: *Codegen, if_expr: Expr.IfExpr, dst_reg: u8, scratch_reg: u8) anyerror!void {
    const cond_reg = scratch_reg;
    const cmp_dst = scratch_reg + 1;
    const zero_reg: u8 = 0;

    const else_label = try self.nextLabel("if_else");
    const end_label = try self.nextLabel("if_end");

    try self.emitExpr(if_expr.cond.*, cond_reg, scratch_reg + 2);
    try self.emitInstr(.cmp, .{
        .dst_reg = cmp_dst,
        .lhs_reg = cond_reg,
        .rhs_reg = zero_reg,
    });
    try self.emitJumpToLabel(.jeq, else_label);
    try self.emitExpr(if_expr.then.*, dst_reg, scratch_reg + 2);
    try self.emitJumpToLabel(.jmp, end_label);
    try self.emitLabel(else_label);
    try self.emitExpr(if_expr.@"else".*, dst_reg, scratch_reg + 2);
    try self.emitLabel(end_label);
}

fn emitGlobalLoad(self: *Codegen, reg: u8, name: []const u8) anyerror!void {
    _ = self.symbol_table.resolve(name) orelse return error.UndefinedSymbol;
    try self.writer.print("ld r{d}, [{s}]\n", .{ reg, name });
}

fn emitSymbolLoad(self: *Codegen, reg: u8, name: []const u8) anyerror!void {
    if (self.active_params) |params| {
        for (params, 0..) |param, i| {
            if (std.mem.eql(u8, param, name)) {
                try self.emitInstr(.add, .{
                    .dst_reg = reg,
                    .lhs_reg = arg_base_reg + @as(u8, @intCast(i)),
                    .rhs_reg = 0,
                });
                return;
            }
        }
    }
    try self.emitGlobalLoad(reg, name);
}

fn emitGlobalStore(self: *Codegen, reg: u8, name: []const u8) anyerror!void {
    _ = self.symbol_table.resolve(name) orelse return error.UndefinedSymbol;
    try self.writer.print("st r{d}, [{s}]\n", .{ reg, name });
}

fn emitLabel(self: *Codegen, label: []const u8) anyerror!void {
    try self.writer.print("{s}:\n", .{label});
}

fn emitJumpToLabel(self: *Codegen, comptime op: Opcode, label: []const u8) anyerror!void {
    try self.writer.print("{s} {s}\n", .{ @tagName(op), label });
}

fn nextLabel(self: *Codegen, prefix: []const u8) anyerror![]const u8 {
    const label = try std.fmt.allocPrint(self.arena.allocator(), "__{s}_{d}", .{
        prefix,
        self.label_counter,
    });
    self.label_counter += 1;
    return label;
}

fn resolveFunctionLabel(self: *Codegen, name: []const u8) ?[]const u8 {
    for (self.functions.items) |fn_def| {
        if (std.mem.eql(u8, fn_def.name, name)) return fn_def.label;
    }
    return null;
}

fn registerAnonFunction(self: *Codegen, lambda: Expr.LambdaExpr) anyerror![]const u8 {
    const label = try self.nextLabel("lambda");
    try self.functions.append(self.arena.allocator(), .{
        .name = label,
        .label = label,
        .lambda = lambda,
    });
    return label;
}

fn evalConstExpr(self: *Codegen, expr: Expr) anyerror!u64 {
    _ = self;
    return switch (expr) {
        .number => |n| n,
        .bool => |b| if (b) 1 else 0,
        .nil => 0,
        else => error.UnsupportedDefineValue,
    };
}

test emitInstr {
    const allocator = std.testing.allocator;

    var buffer: [128]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    var st = SymbolTable.init(allocator);
    defer st.deinit();

    var cg: Codegen = .init(allocator, &writer, &st);
    defer cg.deinit();

    try cg.emitInstr(.li, .{ .dst_reg = 0, .imm_val = 69 });
    try cg.emitInstr(.add, .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 });
    try cg.emitInstr(.not, .{ .reg = 3 });
    try cg.emitInstr(.jmp, .{ .reg = 3, .base_reg = 0, .offset = -82 });
    try cg.emitInstr(.hlt, {});
    try std.testing.expectEqualStrings(
        \\li r0, 69
        \\add r0, r1, r2
        \\not r3
        \\jmp r3, [r0, -82]
        \\hlt
        \\
    , buffer[0..writer.end]);
}

test "genProgram golden define and arithmetic" {
    const allocator = std.testing.allocator;
    const input =
        \\(define x 10)
        \\(define y 20)
        \\(+ x (+ y 2))
    ;

    var reader: parser_mod.Reader = .fixed(input);
    var parser = Parser.init(allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();

    var writer = Writer.Allocating.init(allocator);
    defer writer.deinit();

    var st = SymbolTable.init(allocator);
    defer st.deinit();

    var cg = Codegen.init(allocator, &writer.writer, &st);
    defer cg.deinit();

    try cg.genProgram(&parser, node.list);
    try std.testing.expectEqualStrings(
        \\global entry
        \\x: dw 10
        \\y: dw 20
        \\entry:
        \\ld r11, [x]
        \\ld r15, [y]
        \\li r16, 2
        \\add r12, r15, r16
        \\add r3, r11, r12
        \\hlt
        \\
    , writer.writer.buffered());
}

test "genProgram supports variadic add and nested subtraction" {
    const allocator = std.testing.allocator;
    const input =
        \\(define x 10)
        \\(define y 20)
        \\(+ x y 3 19 (- 20 10))
    ;

    var reader: parser_mod.Reader = .fixed(input);
    var parser = Parser.init(allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();

    var writer = Writer.Allocating.init(allocator);
    defer writer.deinit();

    var st = SymbolTable.init(allocator);
    defer st.deinit();

    var cg = Codegen.init(allocator, &writer.writer, &st);
    defer cg.deinit();

    try cg.genProgram(&parser, node.list);
    const output = writer.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "sub r15, r15, r16\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "add r11, r11, r12\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "add r11, r11, r15\n") != null);
}

test "genProgram golden if branching" {
    const allocator = std.testing.allocator;
    const input = "(if (< 1 2) 7 9)";

    var reader: parser_mod.Reader = .fixed(input);
    var parser = Parser.init(allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();

    var writer = Writer.Allocating.init(allocator);
    defer writer.deinit();

    var st = SymbolTable.init(allocator);
    defer st.deinit();

    var cg = Codegen.init(allocator, &writer.writer, &st);
    defer cg.deinit();

    try cg.genProgram(&parser, node.list);
    try std.testing.expectEqualStrings(
        \\global entry
        \\entry:
        \\li r13, 1
        \\li r14, 2
        \\cmp r15, r13, r14
        \\li r11, 0
        \\jlt __cmp_true_0
        \\jmp __cmp_end_1
        \\__cmp_true_0:
        \\li r11, 1
        \\__cmp_end_1:
        \\cmp r12, r11, r0
        \\jeq __if_else_2
        \\li r3, 7
        \\jmp __if_end_3
        \\__if_else_2:
        \\li r3, 9
        \\__if_end_3:
        \\hlt
        \\
    , writer.writer.buffered());
}

test "genProgram supports function define and call" {
    const allocator = std.testing.allocator;
    const input =
        \\(define (inc x) (+ x 1))
        \\(inc 41)
    ;

    var reader: parser_mod.Reader = .fixed(input);
    var parser = Parser.init(allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();

    var writer = Writer.Allocating.init(allocator);
    defer writer.deinit();

    var st = SymbolTable.init(allocator);
    defer st.deinit();

    var cg = Codegen.init(allocator, &writer.writer, &st);
    defer cg.deinit();
    try cg.genProgram(&parser, node.list);

    const out = writer.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "call __fn_inc\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "__fn_inc:\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ret\n") != null);
}

test "genProgram supports inline lambda call" {
    const allocator = std.testing.allocator;
    const input = "((lambda (x) (+ x 2)) 40)";

    var reader: parser_mod.Reader = .fixed(input);
    var parser = Parser.init(allocator, &reader);
    defer parser.deinit();
    const node = try parser.parse();

    var writer = Writer.Allocating.init(allocator);
    defer writer.deinit();

    var st = SymbolTable.init(allocator);
    defer st.deinit();

    var cg = Codegen.init(allocator, &writer.writer, &st);
    defer cg.deinit();
    try cg.genProgram(&parser, node.list);

    const out = writer.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "call __lambda_") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "__lambda_") != null);
}

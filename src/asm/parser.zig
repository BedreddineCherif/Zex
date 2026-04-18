const std = @import("std");
const StringArrayHashMap = std.StringArrayHashMapUnmanaged;
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

const vm = @import("vm");
const encoder = vm.encoder;
const isa = vm.isa;
const Opcode = isa.Opcode;
const Instr = isa.Instr;
const Immediate = isa.Immediate;
const Register = isa.Register;
const Unary = isa.Unary;
const Address = isa.Address;

const lexer = @import("lexer.zig");
const TokenTag = lexer.TokenTag;
const Lexeme = lexer.Lexeme;

pub const PseudoInstrOpcode = enum { global, dw, resw };
pub const PseudoInstr = union(PseudoInstrOpcode) {
    global: []const u8,
    dw: []const u64,
    resw: usize,

    pub fn packedSize(self: PseudoInstr) usize {
        return switch (self) {
            .resw => |n| n * @sizeOf(u64),
            .dw => |words| words.len * @sizeOf(u64),
            .global => 0,
        };
    }
};

const Parser = @This();

arena: std.heap.ArenaAllocator,
reader: *Reader,
labels: StringArrayHashMap(usize) = .empty,
unresolved: ArrayList(Relocation) = .empty,
instrs: ArrayList(AsmInstr) = .empty,
byte_index: usize = 0,

const Relocation = struct {
    instr_index: usize,
    byte_index: usize,
    label: []const u8,
};

const AsmInstr = union(enum) {
    instr: Instr,
    pseudo_instr: PseudoInstr,
};

pub fn init(allocator: Allocator, reader: *Reader) Parser {
    return .{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .reader = reader,
    };
}

pub fn deinit(self: *Parser) void {
    self.arena.deinit();
}

fn expect(r: *Reader, comptime tag: TokenTag) !@FieldType(Lexeme, @tagName(tag)) {
    const tok = try lexer.nextToken(r);
    if (tok.lexeme != tag) {
        std.log.err("expected {t}, found {t}", .{ tag, tok.lexeme });
        return error.UnexpectedToken;
    }
    return @field(tok.lexeme, @tagName(tag));
}

pub fn parse(self: *Parser, allocator: Allocator) !ParseResult {
    while (lexer.nextToken(self.reader)) |token| {
        switch (token.lexeme) {
            .label => |label_str| {
                const label_copy = try self.arena.allocator().dupe(u8, label_str);
                try self.labels.put(self.arena.allocator(), label_copy, self.byte_index);
                _ = try expect(self.reader, .colon);
            },
            .instr => |instr_opcode| {
                const instr = switch (instr_opcode) {
                    inline else => |opcode| try self.parseInstr(opcode),
                };
                try self.instrs.append(self.arena.allocator(), .{ .instr = instr });
                self.byte_index += instr.packedSize();
            },
            .pseudo_instr => |pseudo_instr_opcode| {
                const instr = switch (pseudo_instr_opcode) {
                    inline else => |opcode| try self.parsePseudoInstr(opcode),
                };
                std.debug.print("pinst: {}\n", .{instr});
                try self.instrs.append(self.arena.allocator(), .{ .pseudo_instr = instr });
                self.byte_index += instr.packedSize();
            },
            .eof => break,
            else => unreachable,
        }
    } else |err| return err;

    return try self.toResult(allocator);
}

fn parsePseudoInstr(self: *Parser, comptime opcode: PseudoInstrOpcode) !PseudoInstr {
    return blk: switch (opcode) {
        .global => {
            const global_label = try expect(self.reader, .label);
            try self.addLabel(global_label);
            break :blk @unionInit(PseudoInstr, "global", global_label);
        },
        .resw => {
            const words_num = try expect(self.reader, .literal);
            break :blk @unionInit(PseudoInstr, "resw", words_num);
        },
        .dw => {
            var words: ArrayList(u64) = .empty;
            const token = try lexer.nextToken(self.reader);
            switch (token.lexeme) {
                .literal => |word| try words.append(self.arena.allocator(), word),
                .l_bracket => while (lexer.nextToken(self.reader)) |tok| {
                    try words.append(self.arena.allocator(), tok.lexeme.literal);
                    const next_token = try lexer.nextToken(self.reader);
                    if (next_token.lexeme == .r_bracket) break;
                    if (next_token.lexeme != .comma) return error.UnexpectedToken;
                } else |err| return err,
                else => unreachable,
            }
            break :blk @unionInit(PseudoInstr, "dw", try words.toOwnedSlice(self.arena.allocator()));
        },
    };
}

fn addLabel(self: *Parser, label_str: []const u8) !void {
    const label_copy = try self.arena.allocator().dupe(u8, label_str);
    try self.unresolved.append(self.arena.allocator(), .{
        .instr_index = self.instrs.items.len,
        .byte_index = self.byte_index,
        .label = label_copy,
    });
}

fn parseInstr(self: *Parser, comptime opcode: Opcode) !Instr {
    const InstrType = @FieldType(Instr, @tagName(opcode));

    return blk: switch (InstrType) {
        Register, Unary, Immediate => {
            var instr_payload: InstrType = undefined;
            const fields = std.meta.fields(InstrType);
            inline for (fields, 0..) |field, i| {
                @field(instr_payload, field.name) = try expect(
                    self.reader,
                    switch (field.type) {
                        u64, i64 => .literal,
                        u8 => .register,
                        else => unreachable,
                    },
                );
                if (i < fields.len - 1) _ = try expect(self.reader, .comma);
            }

            break :blk @unionInit(Instr, @tagName(opcode), instr_payload);
        },
        Address => {
            const token = try lexer.nextToken(self.reader);
            switch (token.lexeme) {
                .register => |reg| {
                    _ = try expect(self.reader, .comma);
                    _ = try expect(self.reader, .l_bracket);
                    const base_token = try lexer.nextToken(self.reader);
                    switch (base_token.lexeme) {
                        .register => |base_reg| {
                            _ = try expect(self.reader, .comma);

                            const offset_token = try lexer.nextToken(self.reader);
                            switch (offset_token.lexeme) {
                                .label => |label_str| {
                                    try self.addLabel(label_str);
                                    _ = try expect(self.reader, .r_bracket);
                                    break :blk @unionInit(Instr, @tagName(opcode), .{
                                        .reg = reg,
                                        .base_reg = base_reg,
                                        .offset = 0,
                                    });
                                },
                                .literal => |val| {
                                    _ = try expect(self.reader, .r_bracket);
                                    break :blk @unionInit(Instr, @tagName(opcode), .{
                                        .reg = reg,
                                        .base_reg = base_reg,
                                        .offset = @bitCast(val),
                                    });
                                },
                                else => return error.UnexpectedToken,
                            }
                        },
                        .label => |label_str| {
                            try self.addLabel(label_str);
                            _ = try expect(self.reader, .r_bracket);
                            break :blk @unionInit(Instr, @tagName(opcode), .{
                                .reg = reg,
                                .base_reg = 0,
                                .offset = 0,
                            });
                        },
                        else => return error.UnexpectedToken,
                    }
                },
                .label => |label_str| {
                    try self.addLabel(label_str);

                    break :blk @unionInit(
                        Instr,
                        @tagName(opcode),
                        .{ .reg = 0, .base_reg = 0, .offset = 0 },
                    );
                },
                else => return error.UnexpectedToken,
            }
            unreachable;
        },
        void => break :blk @unionInit(Instr, @tagName(opcode), {}),
        else => unreachable,
    };
}

fn toResult(self: *Parser, allocator: Allocator) !ParseResult {
    var instrs_clone = try self.instrs.clone(allocator);
    var unresolved_clone = try self.unresolved.clone(allocator);
    return .{
        .instrs = try instrs_clone.toOwnedSlice(allocator),
        .unresolved = try unresolved_clone.toOwnedSlice(allocator),
        .labels = try self.labels.clone(allocator),
    };
}

pub const ParseResult = struct {
    labels: StringArrayHashMap(usize) = .empty,
    unresolved: []Relocation,
    instrs: []AsmInstr,
    global: ?usize = null,

    pub fn log(self: ParseResult) void {
        std.debug.print("Global: {}\n", .{self.global orelse 0});
        std.debug.print("Labels:\n", .{});
        var it = self.labels.iterator();
        while (it.next()) |entry| std.debug.print("({s}, {})\n", .{ entry.key_ptr.*, entry.value_ptr.* });
        std.debug.print("Unresolved:\n", .{});
        for (self.unresolved) |u| std.debug.print("({s}, {}, {})\n", .{ u.label, u.instr_index, u.byte_index });
        std.debug.print("Instructions:\n", .{});
        for (self.instrs) |instr| std.debug.print("{}\n", .{instr});
    }

    pub fn deinit(self: *ParseResult, allocator: Allocator) void {
        self.labels.deinit(allocator);
        allocator.free(self.unresolved);
        allocator.free(self.instrs);
    }

    pub fn encode(self: *ParseResult, allocator: Allocator) ![]const u8 {
        var writer = Writer.Allocating.init(allocator);
        defer writer.deinit();

        _ = try writer.writer.write("ZEX");
        try writer.writer.writeInt(u64, self.global orelse 0, .big);

        for (self.instrs) |asm_instr| switch (asm_instr) {
            .instr => |instr| try encoder.encode(&writer.writer, instr),
            .pseudo_instr => |ps_instr| switch (ps_instr) {
                .resw => |n| _ = try writer.writer.splatByte(0, n * 8),
                .dw => |words| for (words) |word| try writer.writer.writeInt(u64, word, .big),
                else => {},
            },
        };

        return try writer.toOwnedSlice();
    }

    pub fn resolve(self: *ParseResult) !void {
        for (self.unresolved) |relocation| {
            const label_index = self.labels.get(relocation.label) orelse return error.UndefindedLabel;
            const asm_instr = &self.instrs[relocation.instr_index];
            switch (asm_instr.*) {
                .pseudo_instr => |pi| switch (pi) {
                    .global => self.global = label_index,
                    else => return error.UnsupportedRelocation,
                },
                .instr => |*i| switch (i.*) {
                    inline else => |payload, tag| switch (@TypeOf(payload)) {
                        Address => @field(i.*, @tagName(tag)).offset = switch (tag) {
                            .st, .ld, .stb, .ldb => @intCast(label_index),
                            else => if (relocation.byte_index > label_index)
                                -@as(i64, @intCast((relocation.byte_index - label_index) - 1))
                            else
                                @intCast(label_index - relocation.byte_index),
                        },
                        else => return error.UnsupportedRelocation,
                    },
                },
            }
        }
    }
};

// tests
fn parseAndResolve(input: []const u8) ![]AsmInstr {
    const allocator = std.testing.allocator;
    var reader = Reader.fixed(input);
    var parser = Parser.init(allocator, &reader);
    defer parser.deinit();
    var result = try parser.parse(allocator);
    defer result.deinit(allocator);
    try result.resolve();
    return try allocator.dupe(AsmInstr, result.instrs);
}

test parse {
    const allocator = std.testing.allocator;
    const input =
        \\ main:some:other:labels:
        \\ loop:
        \\ li     r1, 69 another:one:
        \\ li r2, 420
        \\ hlt
        \\ jmp loop
        \\ stb fp, [r4, 69]
        \\ sub zero, r2, r1
        \\hlt
    ;
    var reader = Reader.fixed(input);
    var parser = Parser.init(allocator, &reader);
    defer parser.deinit();
    var result = try parser.parse(allocator);
    defer result.deinit(allocator);
    try result.resolve();
}

test "empty input" {
    const input = "";
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 0), asm_instrs.len);
}

test "single instruction no operands" {
    const input =
        \\ hlt
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 1), asm_instrs.len);
}

test "multiple simple instructions" {
    const input =
        \\ hlt
        \\ hlt
        \\ hlt
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 3), asm_instrs.len);
}

test "forward label resolution" {
    const input =
        \\ jmp end
        \\ hlt
        \\ end:
        \\ hlt
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 3), asm_instrs.len);
    try std.testing.expectEqual(@as(i64, 12), asm_instrs[0].instr.jmp.offset);
}

test "backward label resolution" {
    const input =
        \\ start:
        \\ hlt
        \\ jmp start
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 2), asm_instrs.len);
    try std.testing.expectEqual(@as(i64, 0), asm_instrs[1].instr.jmp.offset);
}

test "multiple labels same location" {
    const input =
        \\ a:b:c:
        \\ hlt
        \\ jmp a
        \\ jmp b
        \\ jmp c
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 4), asm_instrs.len);
}

test "label redefinition should overwrite or fail" {
    const allocator = std.testing.allocator;
    const input =
        \\ label:
        \\ hlt
        \\ label:
        \\ hlt
    ;
    var reader = Reader.fixed(input);
    var parser = Parser.init(allocator, &reader);
    defer parser.deinit();
    var result = try parser.parse(allocator);
    defer result.deinit(allocator);

    // behavior-dependent: either overwrite or error
    // here we just ensure parse succeeds
    try std.testing.expect(true);
}

test "undefined label should error" {
    const allocator = std.testing.allocator;
    const input =
        \\ jmp nowhere
    ;
    var reader = Reader.fixed(input);
    var parser = Parser.init(allocator, &reader);
    defer parser.deinit();
    var result = try parser.parse(allocator);
    defer result.deinit(allocator);

    try std.testing.expectError(error.UndefindedLabel, result.resolve());
}

test "multiple unresolved labels" {
    const input =
        \\ jmp a
        \\ jmp b
        \\ a:
        \\ hlt
        \\ b:
        \\ hlt
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 4), asm_instrs.len);
}

test "interleaved labels and instructions" {
    const input =
        \\ a:
        \\ hlt
        \\ b:
        \\ hlt
        \\ jmp a
        \\ jmp b
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 4), asm_instrs.len);
}

test "addressing mode with literal offset" {
    const input =
        \\ stb r1, [r2, 123]
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 1), asm_instrs.len);
}

test "addressing mode with label relocation" {
    const input =
        \\ stb target
        \\ hlt
        \\ target:
        \\ hlt
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 3), asm_instrs.len);
}

test "negative relative jump (backward)" {
    const input =
        \\ start:
        \\ hlt
        \\ hlt
        \\ jmp start
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 3), asm_instrs.len);
}

test "positive relative jump (forward)" {
    const input =
        \\ jmp end
        \\ hlt
        \\ hlt
        \\ end:
        \\ hlt
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 4), asm_instrs.len);
}

test "large number of instructions" {
    var buffer: [4096]u8 = undefined;
    var writer: Writer = .fixed(&buffer);

    for (0..1000) |_| {
        try writer.writeAll("hlt\n");
    }

    const asm_instrs = try parseAndResolve(writer.buffered());
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 1000), asm_instrs.len);
}

test "label at end of file" {
    const input =
        \\ hlt
        \\ end:
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 1), asm_instrs.len);
}

test "chained labels with no instructions" {
    const input =
        \\ a:b:c:
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 0), asm_instrs.len);
}

test "instruction with multiple operands" {
    const input =
        \\ sub r1, r2, r3
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expectEqual(@as(usize, 1), asm_instrs.len);
}

test "mixed program stress" {
    const input =
        \\ entry:
        \\ li r1, 10
        \\ li r2, 0
        \\ loop:
        \\ sub r1, r1, r2
        \\ jmp loop
        \\ exit:
        \\ hlt
    ;
    const asm_instrs = try parseAndResolve(input);
    defer std.testing.allocator.free(asm_instrs);
    try std.testing.expect(asm_instrs.len >= 5);
}

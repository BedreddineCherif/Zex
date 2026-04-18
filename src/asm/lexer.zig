const std = @import("std");
const utils = @import("utils");
const Reader = std.Io.Reader;

const parser = @import("parser.zig");
const PseudoInstrOpcode = parser.PseudoInstrOpcode;
pub const pseudo_instrs = utils.enumFieldMap(PseudoInstrOpcode);

const isa = @import("vm").isa;
const Opcode = isa.Opcode;
pub const instrs = utils.enumFieldMap(Opcode);

pub const register_aliases: std.StaticStringMap(u8) = .initComptime(list_init: {
    @setEvalBranchQuota(10000);
    var alias_list: [32 * 2]struct { []const u8, u8 } = undefined;
    for (0..alias_list.len / 2) |i| {
        alias_list[i] = .{ std.fmt.comptimePrint("r{}", .{i}), i };
        alias_list[i + alias_list.len / 2] = .{
            switch (i) {
                0 => "zero",
                1...2 => std.fmt.comptimePrint("v{}", .{i - 1}),
                3...10 => std.fmt.comptimePrint("a{}", .{i - 3}),
                11...29 => std.fmt.comptimePrint("t{}", .{i - 11}),
                30 => "fp",
                31 => "sp",
                else => unreachable,
            },
            i,
        };
    }
    break :list_init alias_list;
});

pub const TokenTag = enum {
    instr,
    pseudo_instr,
    register,
    literal,
    label,
    l_bracket,
    r_bracket,
    comma,
    colon,
    dot,
    eof,
};

pub const Lexeme = union(TokenTag) {
    instr: Opcode,
    pseudo_instr: PseudoInstrOpcode,
    register: u8,
    literal: u64,
    label: []const u8,
    l_bracket,
    r_bracket,
    comma,
    colon,
    dot,
    eof,
};

pub const Token = struct {
    lexeme: Lexeme,
    location: struct { start: usize = 0, end: usize = 0 } = .{},

    pub fn make(comptime tag: TokenTag, p: @FieldType(Lexeme, @tagName(tag))) Token {
        return .{ .lexeme = @unionInit(Lexeme, @tagName(tag), p) };
    }
};

pub fn nextToken(r: *Reader) !Token {
    var tok: Token = .{
        .lexeme = .eof,
        .location = .{ .start = r.seek, .end = r.seek },
    };
    const State = enum {
        start,
        ident,
        literal,
        literal_end,
        comment,
        end,
        eof,
    };
    state: switch (State.start) {
        .start => {
            const c = r.peekByte() catch |err| switch (err) {
                error.EndOfStream => continue :state .eof,
                else => return err,
            };
            switch (c) {
                ' ', '\n', '\t', '\r' => {
                    r.toss(1);
                    tok.location.start += 1;
                    continue :state .start;
                },
                ';' => continue :state .comment,
                '[', ']', ',', ':', '.' => {
                    r.toss(1);
                    tok.location.end = r.seek;
                    tok.lexeme = switch (c) {
                        '[' => .l_bracket,
                        ']' => .r_bracket,
                        ',' => .comma,
                        ':' => .colon,
                        '.' => .dot,
                        else => unreachable,
                    };
                    break :state;
                },
                'a'...'z', 'A'...'Z', '_' => continue :state .ident,
                '0'...'9' => continue :state .literal,
                else => unreachable,
            }
        },
        .literal => {
            while (r.peekByte()) |c|
                switch (c) {
                    '0'...'9', 'a'...'f', 'A'...'F', 'x', 'o' => {
                        r.toss(1);
                        continue;
                    },
                    else => continue :state .literal_end,
                }
            else |err| switch (err) {
                error.EndOfStream => continue :state .literal_end,
                else => return err,
            }
        },
        .ident => {
            while (r.peekByte()) |c|
                switch (c) {
                    'a'...'z', 'A'...'Z', '_', '0'...'9' => {
                        r.toss(1);
                        continue;
                    },
                    else => continue :state .end,
                }
            else |err| switch (err) {
                error.EndOfStream => continue :state .end,
                else => return err,
            }
        },
        .comment => {
            while (r.takeByte()) |c| {
                if (c == '\n') {
                    tok.location.start = r.seek;
                    continue :state .start;
                }
            } else |err| switch (err) {
                error.EndOfStream => continue :state .eof,
                else => return err,
            }
        },
        .end => {
            tok.location.end = r.seek;
            const identifier_str = r.buffer[tok.location.start..tok.location.end];
            tok.lexeme = if (instrs.get(identifier_str)) |op|
                .{ .instr = op }
            else if (register_aliases.get(identifier_str)) |reg|
                .{ .register = reg }
            else if (pseudo_instrs.get(identifier_str)) |pseudo_instr|
                .{ .pseudo_instr = pseudo_instr }
            else
                .{ .label = identifier_str };
            break :state;
        },
        .literal_end => {
            tok.location.end = r.seek;
            const literal_str = r.buffer[tok.location.start..tok.location.end];
            std.debug.print("lit: #{s}#\n", .{literal_str});
            tok.lexeme = .{ .literal = try std.fmt.parseInt(u64, literal_str, 0) };
            break :state;
        },
        .eof => {
            tok.location.end = tok.location.start;
            tok.lexeme = .eof;
            break :state;
        },
    }
    return tok;
}

// testes
const expectEqualDeep = std.testing.expectEqualDeep;

fn expectTokens(input: []const u8, expected: []const Token) !void {
    var reader: Reader = .fixed(input);
    for (expected) |e| {
        const tok = try nextToken(&reader);
        try expectEqualDeep(e.lexeme, tok.lexeme);
    }
}

test "empty" {
    try expectTokens("", &.{
        Token.make(.eof, {}),
    });
}

test "whitespace" {
    try expectTokens(" \n \r  \t  ", &.{
        Token.make(.eof, {}),
    });
}

test "opcode" {
    try expectTokens("li  add\nstb\rcmp\thlt", &.{
        Token.make(.instr, .li),
        Token.make(.instr, .add),
        Token.make(.instr, .stb),
        Token.make(.instr, .cmp),
        Token.make(.instr, .hlt),
        Token.make(.eof, {}),
    });
}

test "register aliases" {
    try expectTokens("zero  v1\nt18\rfp\tsp r0\rr1\tr31", &.{
        Token.make(.register, 0),
        Token.make(.register, 2),
        Token.make(.register, 29),
        Token.make(.register, 30),
        Token.make(.register, 31),
        Token.make(.register, 0),
        Token.make(.register, 1),
        Token.make(.register, 31),
        Token.make(.eof, {}),
    });
}

test "comments" {
    try expectTokens(
        ";this is a comment\nzero; and it should be ignored \n li ;also this",
        &.{ Token.make(.register, 0), Token.make(.instr, .li), Token.make(.eof, {}) },
    );
}

test "[ ] , : ." {
    try expectTokens("[],:.", &.{
        Token.make(.l_bracket, {}),
        Token.make(.r_bracket, {}),
        Token.make(.comma, {}),
        Token.make(.colon, {}),
        Token.make(.dot, {}),
        Token.make(.eof, {}),
    });
}

test "literals" {
    try expectTokens(
        \\;decimal literals
        \\10 69 
        \\;hex literals
        \\0x2 0xf 0x45
        \\;bin literals
        \\0b10 0b101 0b1000101
        \\;oct literals
        \\0o77 0o64 0o105
    , &.{
        Token.make(.literal, 10),
        Token.make(.literal, 69),
        Token.make(.literal, 2),
        Token.make(.literal, 15),
        Token.make(.literal, 69),
        Token.make(.literal, 2),
        Token.make(.literal, 5),
        Token.make(.literal, 69),
        Token.make(.literal, 63),
        Token.make(.literal, 52),
        Token.make(.literal, 69),
        Token.make(.eof, {}),
    });
}

test "labels" {
    try expectTokens("bedro:someone:else:_:", &.{
        Token.make(.label, "bedro"),
        Token.make(.colon, {}),
        Token.make(.label, "someone"),
        Token.make(.colon, {}),
        Token.make(.label, "else"),
        Token.make(.colon, {}),
        Token.make(.label, "_"),
        Token.make(.colon, {}),
        Token.make(.eof, {}),
    });
}

test "pseudo instrs" {
    try expectTokens("dw 80,70\nresw 17", &.{
        Token.make(.pseudo_instr, .dw),
        Token.make(.literal, 80),
        Token.make(.comma, {}),
        Token.make(.literal, 70),
        Token.make(.pseudo_instr, .resw),
        Token.make(.literal, 17),
    });
}

test "immediate instrs" {
    const expected_reg: []const []const u8 = &.{ "r1", "v0", "t18" };
    const expected_literal: []const u64 = &.{ 69, 0x420, 0b101 };

    const buffer: []const u8 =
        std.fmt.comptimePrint("li {s}, {}\n", .{ expected_reg[0], expected_literal[0] }) ++
        std.fmt.comptimePrint("li {s}, 0x{x}\n", .{ expected_reg[1], expected_literal[1] }) ++
        std.fmt.comptimePrint("li {s}, 0b{b}\n", .{ expected_reg[2], expected_literal[2] });

    var reader: Reader = .fixed(buffer);
    for (0..3) |i| {
        var tok = try nextToken(&reader);
        try expectEqualDeep(@as(Opcode, .li), tok.lexeme.instr);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(u8, register_aliases.get(expected_reg[i]).?), tok.lexeme.register);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(TokenTag, .comma), tok.lexeme);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(u64, expected_literal[i]), tok.lexeme.literal);
    }
}

test "register instrs" {
    const expected_instr: []const []const u8 = &.{ "add", "subf", "and" };
    const expected_reg: []const []const u8 = &.{ "r1", "v0", "t18" };
    const expected_literal: []const u64 = &.{ 69, 0x420, 0b101 };

    const buffer: []const u8 =
        std.fmt.comptimePrint("{s} {s}, {1s}, {}\n", .{ expected_instr[0], expected_reg[0], expected_literal[0] }) ++
        std.fmt.comptimePrint("{s} {s}, {1s}, 0x{x}\n", .{ expected_instr[1], expected_reg[1], expected_literal[1] }) ++
        std.fmt.comptimePrint("{s} {s}, {1s}, 0b{b}\n", .{ expected_instr[2], expected_reg[2], expected_literal[2] });

    var reader: Reader = .fixed(buffer);
    for (0..3) |i| {
        var tok = try nextToken(&reader);
        try expectEqualDeep(@as(Opcode, instrs.get(expected_instr[i]).?), tok.lexeme.instr);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(u8, register_aliases.get(expected_reg[i]).?), tok.lexeme.register);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(TokenTag, .comma), tok.lexeme);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(u8, register_aliases.get(expected_reg[i]).?), tok.lexeme.register);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(TokenTag, .comma), tok.lexeme);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(u64, expected_literal[i]), tok.lexeme.literal);
    }
}

test "unary instrs" {
    const expected_instr: []const []const u8 = &.{ "not", "neg" };
    const expected_reg: []const []const u8 = &.{ "r0", "t0" };

    const buffer: []const u8 =
        std.fmt.comptimePrint("{s} {s}\n", .{ expected_instr[0], expected_reg[0] }) ++
        std.fmt.comptimePrint("{s} {s}\n", .{ expected_instr[1], expected_reg[1] });

    var reader: Reader = .fixed(buffer);
    for (0..2) |i| {
        var tok = try nextToken(&reader);
        try expectEqualDeep(@as(Opcode, instrs.get(expected_instr[i]).?), tok.lexeme.instr);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(u8, register_aliases.get(expected_reg[i]).?), tok.lexeme.register);
    }
}

test "address instrs" {
    const expected_instr: []const []const u8 = &.{ "jmp", "call", "jge" };
    const expected_reg: []const []const u8 = &.{ "r1", "v0", "t18" };
    const expected_literal: []const u64 = &.{ 69, 0x420, 0b101 };

    const buffer: []const u8 =
        std.fmt.comptimePrint("{s} {s}, [{1s}, {}]\n", .{ expected_instr[0], expected_reg[0], expected_literal[0] }) ++
        std.fmt.comptimePrint("{s} {s}, [{1s}, 0x{x}]\n", .{ expected_instr[1], expected_reg[1], expected_literal[1] }) ++
        std.fmt.comptimePrint("{s} {s}, [{1s}, 0b{b}]\n", .{ expected_instr[2], expected_reg[2], expected_literal[2] });

    var reader: Reader = .fixed(buffer);
    for (0..3) |i| {
        var tok = try nextToken(&reader);
        try expectEqualDeep(@as(Opcode, instrs.get(expected_instr[i]).?), tok.lexeme.instr);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(u8, register_aliases.get(expected_reg[i]).?), tok.lexeme.register);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(TokenTag, .comma), tok.lexeme);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(TokenTag, .l_bracket), tok.lexeme);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(u8, register_aliases.get(expected_reg[i]).?), tok.lexeme.register);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(TokenTag, .comma), tok.lexeme);
        tok = try nextToken(&reader);
        try expectEqualDeep(@as(u64, expected_literal[i]), tok.lexeme.literal);
        tok = try nextToken(&reader);
        try expectEqualDeep(.r_bracket, tok.lexeme);
    }
}

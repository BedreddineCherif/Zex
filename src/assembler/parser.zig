const std = @import("std");
const ArrrayList = std.ArrayList;
const Reader = std.Io.Reader;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const isa = @import("isa");
const Opcode = isa.Opcode;

pub const instrs: std.StaticStringMap(Opcode) = .initComptime(list_init: {
    const opcode_info = @typeInfo(Opcode).@"enum";
    var instrs_list: [opcode_info.fields.len]struct { []const u8, Opcode } = undefined;
    for (opcode_info.fields, 0..) |field, i| instrs_list[i] = .{ field.name, @enumFromInt(i) };
    break :list_init instrs_list;
});

const Parser = @This();

arena: Arena,
reader: *Reader,

pub fn parse(self: *Parser) !ParseResult {
    var res = ParseResult{};
    while (self.reader.takeDelimiter('\n')) |line_opt| {
        const line = line_opt orelse break;
        try self.parseLine(line, &res);
    } else |err| return err;
    return res;
}

/// parse a line: [<label>:] [<asm_instr>] [;<comment>]
fn parseLine(self: *Parser, line: []const u8, res: *ParseResult) !void {
    std.debug.print("\n#{s}#\n", .{line});
    if (line.len == 0) return;

    const comment_start = std.mem.indexOfScalar(u8, line, ';') orelse line.len;
    const label_end = if (std.mem.indexOfScalar(u8, line[0..comment_start], ':')) |i| i + 1 else 0;

    const instr_str = line[label_end..comment_start];
    try self.parseInstr(instr_str, res);
}

fn parseInstr(self: *Parser, str: []const u8, res: *ParseResult) !void {
    const instr_str = std.mem.trim(u8, str, " ");
    if (instr_str.len == 0) return;
    _ = res;
    _ = self;
    std.debug.print("\n*{s}*\n", .{instr_str});
}

pub fn init(allocator: Allocator, reader: *Reader) Parser {
    return .{
        .arena = .init(allocator),
        .reader = reader,
    };
}

pub fn deinit(self: *Parser) void {
    self.arena.deinit();
}

test parseLine {
    const allocator = std.testing.allocator;
    const input =
        \\main: li r1, 23        ;the first number
        \\      li r2, 2         ; the second number
        \\      mul zero, r1, r2 ; the last instr of the "main:" label;
        \\ ; here is the end of the program
        \\end:
        \\      hlt; stop the program
        \\
    ;
    var reader: Reader = .fixed(input);

    var parser: Parser = .init(allocator, &reader);
    const res = try parser.parse();
    std.debug.print("\n{}\n", .{res});
}

const ParseResult = struct {
    instrs: ArrrayList(isa.Instr) = .empty,
};

// const AsmInstr = union(enum) {
//     instr: isa.Instr,
//     pseudo_instr: PseudoInstr,
// };
//
// const PseudoInstr = union(PseudoInstrTag) {};
// const PseudoInstrTag = enum {
//     db,
//     dw,
//     dd,
//     res,
//     times,
// };

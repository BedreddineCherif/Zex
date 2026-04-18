const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Parser = @import("parser.zig");
const vm = @import("vm");
const Instr = vm.isa.Instr;

pub fn assemble(allocator: Allocator, reader: *Reader) ![]const u8 {
    var parser: Parser = .init(allocator, reader);
    defer parser.deinit();
    var result = try parser.parse(allocator);
    defer result.deinit(allocator);
    try result.resolve();
    result.log();
    return result.encode(allocator);
}

test "assembler entry offset" {
    const allocator = std.testing.allocator;
    const input =
        \\x: dw 10
        \\global entry
        \\entry:
        \\hlt
    ;

    var reader = Reader.fixed(input);
    const binary = try assemble(allocator, &reader);
    defer allocator.free(binary);

    // Binary format: "ZEX" (3) + entry (8) + data/instructions
    // x: dw 10 = 8 bytes, hlt = 1 byte
    // Entry should point to byte 11 (after "ZEX" + entry field + x: dw 10)

    // Read entry value from bytes 3-10 (big endian)
    const entry_offset = std.mem.readInt(u64, binary[3..11], .big);

    // Expected: entry at byte 11 (where "entry:" label is)
    // 3 bytes "ZEX" + 8 bytes entry field + 8 bytes "x: dw 10" = byte 19...
    // Actually entry: comes after x:dw, so:
    // Header = 11 bytes, x data = 8 bytes, entry at byte 19
    try std.testing.expectEqual(@as(u64, 19), entry_offset);
}

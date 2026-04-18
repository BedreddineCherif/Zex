const std = @import("std");
const isa = @import("isa.zig");
const Instr = isa.Instr;

test "size" {
    const instrs: []const Instr = &.{
        .{ .li = .{ .dst_reg = 0, .imm_val = 69 } },
        .{ .add = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .{ .jmp = .{ .reg = 2, .base_reg = 8, .offset = 38 } },
        .hlt,
    };
    const expected: []const usize = &.{ 10, 4, 11, 1 };
    for (instrs, expected) |i, e| try std.testing.expectEqual(e, i.packedSize());
}

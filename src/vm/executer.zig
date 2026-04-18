const std = @import("std");
const VM = @import("core.zig");
const isa = @import("isa.zig");
const encoder = @import("encoder.zig");
const Instr = isa.Instr;
const Immediate = isa.Immediate;
const Register = isa.Register;
const Unary = isa.Unary;
const Address = isa.Address;

pub fn executeInstr(self: *VM, instr: Instr) void {
    switch (instr) {
        inline else => |payload, tag| switch (@TypeOf(payload)) {
            void => {
                if (tag == .hlt) {
                    self.running = false;
                } else if (tag == .ret) {
                    if (self.sp == 0) unreachable;
                    self.sp -= 1;
                    self.pc = self.call_stack[self.sp];
                } else self.pc += instr.packedSize();
            },
            Immediate => {
                self.registers[payload.dst_reg] = payload.imm_val;
                self.pc += instr.packedSize();
            },
            Register => {
                const lhs = self.registers[payload.lhs_reg];
                const rhs = self.registers[payload.rhs_reg];
                const dst = &self.registers[payload.dst_reg];

                switch (tag) {
                    .add => dst.* = lhs +% rhs,
                    .addf => dst.* = @as(u64, @bitCast(@as(f64, @bitCast(lhs)) + @as(f64, @bitCast(rhs)))),

                    .sub => dst.* = lhs - rhs,
                    .subf => dst.* = @as(u64, @bitCast(@as(f64, @bitCast(lhs)) - @as(f64, @bitCast(rhs)))),

                    .mul => dst.* = lhs *% rhs,
                    .mulf => dst.* = @as(u64, @bitCast(@as(f64, @bitCast(lhs)) * @as(f64, @bitCast(rhs)))),

                    .@"and" => dst.* = lhs & rhs,
                    .@"or" => dst.* = lhs | rhs,
                    .xor => dst.* = lhs ^ rhs,

                    .shl => dst.* = lhs << @truncate(rhs),
                    .shr => dst.* = lhs >> @truncate(rhs),

                    .cmp => {
                        self.flags.equal = lhs == rhs;
                        self.flags.less = lhs < rhs;
                    },
                    .cmps => {
                        const a: i64 = @bitCast(lhs);
                        const b: i64 = @bitCast(rhs);
                        self.flags.equal = a == b;
                        self.flags.less = a < b;
                    },
                    else => unreachable,
                }
                self.pc += instr.packedSize();
            },
            Unary => {
                const reg = payload.reg;
                const val = self.registers[reg];

                switch (tag) {
                    .not => self.registers[reg] = ~val,
                    .neg => self.registers[reg] = @as(u64, @bitCast(-@as(i64, @bitCast(val)))),
                    else => unreachable,
                }
                self.pc += instr.packedSize();
            },
            Address => {
                const equal = self.flags.equal;
                const less = self.flags.less;

                const dst = payload.reg;
                const jmp_addr_res = if (payload.offset < 0)
                    @subWithOverflow(self.pc, @abs(payload.offset) + 1)
                else
                    @addWithOverflow(self.pc, @abs(payload.offset));

                const mem_addr_res = if (payload.offset < 0)
                    @subWithOverflow(self.registers[payload.base_reg], @abs(payload.offset) + 1)
                else
                    @addWithOverflow(self.registers[payload.base_reg], @abs(payload.offset));

                switch (tag) {
                    .jmp => {
                        if (payload.base_reg != 0) {
                            if (mem_addr_res[1] != 0) unreachable;
                            self.pc = @intCast(mem_addr_res[0]);
                        } else {
                            if (jmp_addr_res[1] != 0) unreachable;
                            self.pc = @intCast(jmp_addr_res[0]);
                        }
                    },

                    .call => {
                        if (self.sp >= self.call_stack.len) unreachable;
                        self.call_stack[self.sp] = self.pc + instr.packedSize();
                        self.sp += 1;
                        if (payload.base_reg != 0) {
                            if (mem_addr_res[1] != 0) unreachable;
                            self.pc = mem_addr_res[0];
                        } else {
                            if (jmp_addr_res[1] != 0) unreachable;
                            self.pc = jmp_addr_res[0];
                        }
                    },

                    .jeq, .jne, .jlt, .jle, .jgt, .jge => {
                        if (jmp_addr_res[1] != 0) unreachable;
                        const take = switch (tag) {
                            .jeq => equal,
                            .jne => !equal,
                            .jlt => less,
                            .jle => less or equal,
                            .jgt => !less,
                            .jge => !less or equal,
                            else => unreachable,
                        };

                        self.pc = if (take) jmp_addr_res[0] else self.pc + instr.packedSize();
                    },

                    .ld => {
                        if (mem_addr_res[1] != 0) unreachable;
                        var reader: std.Io.Reader = .fixed(self.memory[mem_addr_res[0]..]);
                        self.registers[dst] = reader.takeInt(u64, .big) catch unreachable;
                        self.pc += instr.packedSize();
                    },
                    .st => {
                        if (mem_addr_res[1] != 0) unreachable;
                        var writer: std.Io.Writer = .fixed(self.memory[mem_addr_res[0]..]);
                        writer.writeInt(u64, self.registers[dst], .big) catch unreachable;
                        self.pc += instr.packedSize();
                    },
                    .ldb => {
                        if (mem_addr_res[1] != 0) unreachable;
                        var reader: std.Io.Reader = .fixed(self.memory[mem_addr_res[0]..]);
                        self.registers[dst] = reader.takeByte() catch unreachable;
                        self.pc += instr.packedSize();
                    },
                    .stb => {
                        if (mem_addr_res[1] != 0) unreachable;
                        self.memory[mem_addr_res[0]] = @truncate(self.registers[dst]);
                        self.pc += instr.packedSize();
                    },
                    else => unreachable,
                }
            },
            else => unreachable,
        },
    }
}

// tests
fn run(program: []const Instr) !VM {
    const allocator = std.testing.allocator;
    var machine: VM = .init(executeInstr, encoder.encode, encoder.decode);
    const encoded_program = try encoder.encodeProgram(allocator, program);
    defer allocator.free(encoded_program);
    @memcpy(machine.memory[0..encoded_program.len], encoded_program);
    try machine.execute(0);
    return machine;
}

const expectEqual = std.testing.expectEqual;
test "li" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 0, .imm_val = 69 } },
        .hlt,
    });

    try expectEqual(@as(u64, 69), vm.registers[0]);
}

test "add" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 13 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 52 } },
        .{ .add = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, 65), vm.registers[0]);
}

test "add with neg" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 13 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 10 } },
        .{ .neg = .{ .reg = 1 } },
        .{ .add = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, @bitCast(@as(i64, -3))), vm.registers[0]);
}

test "addf" {
    const one_five: f64 = 1.5;
    const two_five: f64 = 2.5;
    const four: f64 = 4.0;
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = @bitCast(one_five) } },
        .{ .li = .{ .dst_reg = 2, .imm_val = @bitCast(two_five) } },
        .{ .addf = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, @bitCast(four)), vm.registers[0]);
}

test "sub" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 20 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 8 } },
        .{ .sub = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, 12), vm.registers[0]);
}

test "sub with neg" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 20 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 8 } },
        .{ .neg = .{ .reg = 1 } },
        .{ .sub = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, @bitCast(@as(i64, -28))), vm.registers[0]);
}

test "subf" {
    const five: f64 = 5.0;
    const two_five: f64 = 2.5;
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = @bitCast(five) } },
        .{ .li = .{ .dst_reg = 2, .imm_val = @bitCast(two_five) } },
        .{ .subf = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, @bitCast(two_five)), vm.registers[0]);
}

test "mul" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 6 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 7 } },
        .{ .mul = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, 42), vm.registers[0]);
}

test "mul with neg" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 23 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 3 } },
        .{ .neg = .{ .reg = 2 } },
        .{ .mul = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, @bitCast(@as(i64, -69))), vm.registers[0]);
}

test "mulf" {
    const three: f64 = 3.0;
    const four: f64 = 4.0;
    const twelve: f64 = 12.0;
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = @bitCast(three) } },
        .{ .li = .{ .dst_reg = 2, .imm_val = @bitCast(four) } },
        .{ .mulf = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, @bitCast(twelve)), vm.registers[0]);
}

test "and" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 0b1100 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 0b1010 } },
        .{ .@"and" = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, 0b1000), vm.registers[0]);
}

test "or" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 0b1100 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 0b1010 } },
        .{ .@"or" = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, 0b1110), vm.registers[0]);
}

test "xor" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 0b1100 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 0b1010 } },
        .{ .xor = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, 0b0110), vm.registers[0]);
}

test "not" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 0, .imm_val = 0b1100 } },
        .{ .not = .{ .reg = 0 } },
        .hlt,
    });
    try expectEqual(@as(u64, ~@as(u64, 0b1100)), vm.registers[0]);
}

test "neg" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 0, .imm_val = 42 } },
        .{ .neg = .{ .reg = 0 } },
        .hlt,
    });
    try expectEqual(@as(u64, @bitCast(@as(i64, -42))), vm.registers[0]);
}

test "shl" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 1 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 4 } },
        .{ .shl = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, 16), vm.registers[0]);
}

test "shr" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 16 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 2 } },
        .{ .shr = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(@as(u64, 4), vm.registers[0]);
}

test "cmp equal" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 10 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 10 } },
        .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(true, vm.flags.equal);
    try expectEqual(false, vm.flags.less);
}

test "cmp less" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 5 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 10 } },
        .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(false, vm.flags.equal);
    try expectEqual(true, vm.flags.less);
}

test "cmps equal" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = @bitCast(@as(i64, -5)) } },
        .{ .li = .{ .dst_reg = 2, .imm_val = @bitCast(@as(i64, -5)) } },
        .{ .cmps = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(true, vm.flags.equal);
    try expectEqual(false, vm.flags.less);
}

test "cmps less" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = @bitCast(@as(i64, -10)) } },
        .{ .li = .{ .dst_reg = 2, .imm_val = @bitCast(@as(i64, 5)) } },
        .{ .cmps = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    });
    try expectEqual(false, vm.flags.equal);
    try expectEqual(true, vm.flags.less);
}

test "jmp" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 0, .imm_val = 99 } },
        .{ .li = .{ .dst_reg = 1, .imm_val = 41 } },
        .{ .jmp = .{ .reg = 0, .base_reg = 0, .offset = 21 } },
        .{ .li = .{ .dst_reg = 0, .imm_val = 69 } }, // jmp over this
        .hlt,
    });
    try expectEqual(@as(usize, 41), vm.pc);
    try expectEqual(@as(u64, 99), vm.registers[0]);
}

test "jeq taken" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 0, .imm_val = 13 } },
        .{ .li = .{ .dst_reg = 1, .imm_val = 10 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 10 } },
        .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .{ .jeq = .{ .reg = 0, .base_reg = 3, .offset = 21 } },
        .{ .li = .{ .dst_reg = 0, .imm_val = 94 } }, // jmp over this
        .hlt,
    });
    try expectEqual(@as(usize, 55), vm.pc);
    try expectEqual(@as(u64, 13), vm.registers[0]);
}

test "jeq not taken" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 10 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 20 } },
        .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .{ .jeq = .{ .reg = 0, .base_reg = 0, .offset = 420 } }, // shouldn't do this
        .hlt,
    });
    try expectEqual(@as(usize, 35), vm.pc);
}

test "jne taken" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 10 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 20 } },
        .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .{ .jne = .{ .reg = 0, .base_reg = 0, .offset = 21 } },
        .{ .li = .{ .dst_reg = 0, .imm_val = 94 } }, // jmp over this
        .hlt,
    });
    try expectEqual(@as(usize, 45), vm.pc);
    try expectEqual(@as(u64, 0), vm.registers[0]);
}

test "call and ret roundtrip" {
    const vm = try run(&.{
        .{ .li = .{ .dst_reg = 0, .imm_val = 1 } },
        .{ .call = .{ .reg = 0, .base_reg = 0, .offset = 12 } },
        .hlt,
        .{ .li = .{ .dst_reg = 0, .imm_val = 42 } },
        .ret,
    });
    try expectEqual(@as(u64, 42), vm.registers[0]);
}

// test "jne not taken" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 10 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 10 } },
//         .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
//         .{ .li = .{ .dst_reg = 3, .imm_val = 44 } },
//         .{ .jne = .{ .reg = 0, .base_reg = 3, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(usize, 45), vm.pc);
// }
//
// test "jlt taken" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 5 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 10 } },
//         .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
//         .{ .li = .{ .dst_reg = 3, .imm_val = 44 } },
//         .{ .jlt = .{ .reg = 0, .base_reg = 3, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(usize, 45), vm.pc);
// }
//
// test "jlt not taken" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 10 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 5 } },
//         .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
//         .{ .li = .{ .dst_reg = 3, .imm_val = 44 } },
//         .{ .jlt = .{ .reg = 0, .base_reg = 3, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(usize, 45), vm.pc);
// }
//
// test "jle taken equal" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 10 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 10 } },
//         .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
//         .{ .li = .{ .dst_reg = 3, .imm_val = 44 } },
//         .{ .jle = .{ .reg = 0, .base_reg = 3, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(usize, 45), vm.pc);
// }
//
// test "jle taken less" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 5 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 10 } },
//         .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
//         .{ .li = .{ .dst_reg = 3, .imm_val = 44 } },
//         .{ .jle = .{ .reg = 0, .base_reg = 3, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(usize, 45), vm.pc);
// }
//
// test "jgt taken" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 10 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 5 } },
//         .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
//         .{ .li = .{ .dst_reg = 3, .imm_val = 44 } },
//         .{ .jgt = .{ .reg = 0, .base_reg = 3, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(usize, 45), vm.pc);
// }
//
// test "jgt not taken" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 5 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 10 } },
//         .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
//         .{ .li = .{ .dst_reg = 3, .imm_val = 44 } },
//         .{ .jgt = .{ .reg = 0, .base_reg = 3, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(usize, 45), vm.pc);
// }
//
// test "jge taken equal" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 10 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 10 } },
//         .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
//         .{ .li = .{ .dst_reg = 3, .imm_val = 44 } },
//         .{ .jge = .{ .reg = 0, .base_reg = 3, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(usize, 45), vm.pc);
// }
//
// test "jge taken greater" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 10 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 5 } },
//         .{ .cmp = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
//         .{ .li = .{ .dst_reg = 3, .imm_val = 44 } },
//         .{ .jge = .{ .reg = 0, .base_reg = 3, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(usize, 45), vm.pc);
// }
//
// test "call and ret" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 20 } },
//         .{ .call = .{ .reg = 0, .base_reg = 1, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(usize, 21), vm.pc);
// }
//
// test "hlt" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 0, .imm_val = 42 } },
//         .hlt,
//         .{ .li = .{ .dst_reg = 1, .imm_val = 99 } },
//     });
//     try expectEqual(false, vm.running);
//     try expectEqual(@as(u64, 42), vm.registers[0]);
// }
//
// test "ld" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 0 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 0xDEADBEEF } },
//         .{ .st = .{ .reg = 2, .base_reg = 1, .offset = 0 } },
//         .{ .ld = .{ .reg = 0, .base_reg = 1, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(u64, 0xDEADBEEF), vm.registers[0]);
// }
//
// test "st" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 100 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 0xCAFEBABE } },
//         .{ .st = .{ .reg = 2, .base_reg = 1, .offset = 0 } },
//         .hlt,
//     });
//     const val = std.mem.readInt(u64, vm.memory[100..108], .big);
//     try expectEqual(@as(u64, 0xCAFEBABE), val);
// }
//
// test "ldb" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 0 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 0xAB } },
//         .{ .stb = .{ .reg = 2, .base_reg = 1, .offset = 0 } },
//         .{ .ldb = .{ .reg = 0, .base_reg = 1, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(u64, 0xAB), vm.registers[0]);
// }
//
// test "stb" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 100 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 0x42 } },
//         .{ .stb = .{ .reg = 2, .base_reg = 1, .offset = 0 } },
//         .hlt,
//     });
//     try expectEqual(@as(u8, 0x42), vm.memory[100]);
// }
//
// test "ld with offset" {
//     const vm = try run(&.{
//         .{ .li = .{ .dst_reg = 1, .imm_val = 0 } },
//         .{ .li = .{ .dst_reg = 2, .imm_val = 0x12345678 } },
//         .{ .st = .{ .reg = 2, .base_reg = 1, .offset = 16 } },
//         .{ .ld = .{ .reg = 0, .base_reg = 1, .offset = 16 } },
//         .hlt,
//     });
//     try expectEqual(@as(u64, 0x12345678), vm.registers[0]);
// }

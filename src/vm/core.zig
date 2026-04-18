const std = @import("std");
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;
const isa = @import("isa.zig");
const Instr = isa.Instr;
const encoder = @import("encoder.zig");
const executer = @import("executer.zig");

const REGISTER_COUNT = 32;
const MEMORY_SIZE = 64 * 1024;
const STACK_SIZE = 1024;
const HEAP_START = 48 * 1024;

const VM = @This();

registers: [REGISTER_COUNT]u64,
memory: [MEMORY_SIZE]u8,
pc: usize,
call_stack: [STACK_SIZE]u64,
sp: usize,
heap_ptr: usize,
flags: struct { equal: bool, less: bool },
running: bool,

executeInstr: *const fn (*VM, Instr) void,
encodeInstr: *const fn (*Writer, Instr) anyerror!void,
decodeInstr: *const fn (*Reader) anyerror!Instr,

pub fn init(
    executeInstr: *const fn (*VM, Instr) void,
    encodeInstr: *const fn (*Writer, Instr) anyerror!void,
    decodeInstr: *const fn (*Reader) anyerror!Instr,
) VM {
    return .{
        .registers = [_]u64{0} ** REGISTER_COUNT,
        .memory = [_]u8{0} ** MEMORY_SIZE,
        .pc = 0,
        .call_stack = [_]u64{0} ** STACK_SIZE,
        .sp = 0,
        .heap_ptr = HEAP_START,
        .flags = .{ .less = false, .equal = false },
        .running = false,

        .executeInstr = executeInstr,
        .encodeInstr = encodeInstr,
        .decodeInstr = decodeInstr,
    };
}

pub fn loadBin(self: *VM, program: []const u8) !usize {
    var reader: Reader = .fixed(program);
    const magic_number = try reader.take(3);
    if (!std.mem.eql(u8, magic_number, "ZEX")) return error.InvalidProgram;
    const entry = try reader.takeInt(usize, .big);
    @memcpy(self.memory[0..reader.bufferedLen()], reader.buffered());
    return entry;
}

pub fn allocWords(self: *VM, words: usize) !usize {
    const bytes = words * @sizeOf(u64);
    const start = self.heap_ptr;
    if (start + bytes > MEMORY_SIZE) return error.OutOfMemory;
    self.heap_ptr += bytes;
    return start;
}

pub fn execute(self: *VM, entry: usize) !void {
    self.pc = entry;
    self.running = true;

    var reader: Reader = .fixed(&self.memory);
    reader.seek = self.pc;

    while (self.running) {
        const instr = try self.decodeInstr(&reader);
        std.debug.print("{}: {}\n", .{ self.pc, instr });
        self.executeInstr(self, instr);
        if (self.running) reader.seek = self.pc;
    }
}

test "main" {
    const allocator = std.testing.allocator;
    const program: []const Instr = &.{
        .{ .li = .{ .dst_reg = 1, .imm_val = 23 } },
        .{ .li = .{ .dst_reg = 2, .imm_val = 3 } },
        .{ .mul = .{ .dst_reg = 0, .lhs_reg = 1, .rhs_reg = 2 } },
        .hlt,
    };
    const encoded_program = try encoder.encodeProgram(allocator, program);
    defer allocator.free(encoded_program);

    var machine: VM = .init(executer.executeInstr, encoder.encode, encoder.decode);
    @memcpy(machine.memory[0..encoded_program.len], encoded_program);

    try machine.execute(0);

    try std.testing.expectEqual(69, machine.registers[0]);
    try std.testing.expectEqual(23, machine.registers[1]);
    try std.testing.expectEqual(3, machine.registers[2]);
}

test "allocWords bump allocator" {
    var machine: VM = .init(executer.executeInstr, encoder.encode, encoder.decode);
    const first = try machine.allocWords(2);
    const second = try machine.allocWords(3);
    try std.testing.expectEqual(@as(usize, HEAP_START), first);
    try std.testing.expectEqual(first + 16, second);
}

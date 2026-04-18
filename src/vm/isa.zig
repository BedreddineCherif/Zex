const std = @import("std");

pub const Opcode = enum {
    nop,

    li,

    add,
    addf,
    sub,
    subf,
    mul,
    mulf,

    @"and",
    @"or",
    xor,
    not,
    neg,

    shl,
    shr,

    cmp,
    cmps,
    jmp,
    jeq,
    jne,
    jlt,
    jle,
    jgt,
    jge,

    call,
    ret,

    ld,
    st,
    ldb,
    stb,

    hlt,
};

pub const Immediate = struct { dst_reg: u8, imm_val: u64 };

pub const Register = struct { dst_reg: u8, lhs_reg: u8, rhs_reg: u8 };

pub const Unary = struct { reg: u8 };

pub const Address = struct { reg: u8, base_reg: u8, offset: isize };

pub const Instr = union(Opcode) {
    nop,

    li: Immediate,

    add: Register,
    addf: Register,
    sub: Register,
    subf: Register,
    mul: Register,
    mulf: Register,

    @"and": Register,
    @"or": Register,
    xor: Register,

    not: Unary,
    neg: Unary,

    shl: Register,
    shr: Register,

    cmp: Register,
    cmps: Register,
    jmp: Address,
    jeq: Address,
    jne: Address,
    jlt: Address,
    jle: Address,
    jgt: Address,
    jge: Address,

    call: Address,
    ret,

    ld: Address,
    st: Address,
    ldb: Address,
    stb: Address,

    hlt,

    pub fn packedSize(self: Instr) usize {
        switch (self) {
            inline else => |payload| {
                const InstrType = @TypeOf(payload);
                if (InstrType == void) return 1;
                const fields = std.meta.fields(InstrType);
                comptime var size = 0;
                inline for (fields) |field| size += @sizeOf(field.type);
                return size + 1;
            },
        }
    }
};

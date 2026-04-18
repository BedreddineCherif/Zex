const std = @import("std");
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;
const Allocator = std.mem.Allocator;
const isa = @import("isa.zig");
const Opcode = isa.Opcode;
const Instr = isa.Instr;
const Register = isa.Register;
const Unary = isa.Unary;
const Immediate = isa.Immediate;
const Address = isa.Address;

pub fn encodeProgram(allocator: Allocator, program: []const Instr) ![]const u8 {
    var writer = Writer.Allocating.init(allocator);
    defer writer.deinit();

    for (program) |instr| try encode(&writer.writer, instr);

    return try writer.toOwnedSlice();
}

pub fn decode(r: *Reader) !Instr {
    switch (@as(Opcode, @enumFromInt(try r.takeByte()))) {
        inline else => |tag| {
            const InstrType = @FieldType(Instr, @tagName(tag));
            if (InstrType == void) return @unionInit(Instr, @tagName(tag), {});

            var instr_payload: InstrType = undefined;

            const fields = std.meta.fields(InstrType);
            inline for (fields) |field|
                @field(instr_payload, field.name) = try r.takeInt(field.type, .big);

            return @unionInit(Instr, @tagName(tag), instr_payload);
        },
    }
}

pub fn encode(w: *Writer, instr: Instr) !void {
    switch (instr) {
        inline else => |payload, tag| {
            try w.writeInt(u8, @intFromEnum(tag), .big);

            if (@TypeOf(payload) == void) return;

            const fields = std.meta.fields(@TypeOf(payload));
            inline for (fields) |field| {
                std.debug.print("{}: {}\n", .{ field.type, @field(payload, field.name) });
                try w.writeInt(field.type, @field(payload, field.name), .big);
            }
        },
    }
}

const std = @import("std");

pub fn enumFieldMap(comptime E: type) std.StaticStringMap(E) {
    const info = @typeInfo(E).@"enum";

    const KV = struct { []const u8, E };
    var list: [info.fields.len]KV = undefined;

    for (info.fields, 0..) |field, i| list[i] = .{ field.name, @field(E, field.name) };

    return std.StaticStringMap(E).initComptime(list);
}

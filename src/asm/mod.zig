const std = @import("std");
pub const lexer = @import("lexer.zig");
pub const Parser = @import("parser.zig");
pub const Assembler = @import("assembler.zig");

test {
    std.testing.refAllDecls(lexer);
    std.testing.refAllDecls(Parser);
    std.testing.refAllDecls(Assembler);
}

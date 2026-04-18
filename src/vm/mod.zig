pub const VM = @import("core.zig");
pub const encoder = @import("encoder.zig");
pub const isa = @import("isa.zig");
pub const executer = @import("executer.zig");

test {
    _ = @import("isa_test.zig");
}

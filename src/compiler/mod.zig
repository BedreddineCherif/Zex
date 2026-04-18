pub const lexer = @import("lexer.zig");
pub const Parser = @import("parser.zig");
pub const codegen = @import("codegen.zig");
pub const SymbolTable = @import("symbol_table.zig").SymbolTable;

test {
    _ = lexer;
    _ = Parser;
    _ = codegen;
    _ = SymbolTable;
}

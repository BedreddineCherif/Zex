const std = @import("std");
const Reader = std.Io.Reader;
const utils = @import("utils");
const vm = @import("vm");
const assembler = @import("assembler");
const compiler = @import("compiler");

const Commands = enum { compile, assemble, run };
const commands = utils.enumFieldMap(Commands);

const FileType = enum { zex, zsm, zin };
const file_types = utils.enumFieldMap(FileType);

fn usage() noreturn {
    const usage_msg =
        \\Usage: zex <command> <input_file> 
        \\Commands:
        \\    compile   Compile .zex to .zsm assembly
        \\    assemble  Assemble .zsm to .zin binary
        \\    run       Run .zin binary
    ;
    std.debug.print(usage_msg ++ "\n", .{});
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var args_it = init.minimal.args.iterate();
    _ = args_it.skip(); // skip binary path
    const cmd_str = args_it.next() orelse {
        std.debug.print("Missing command\n", .{});
        usage();
    };
    const cmd = commands.get(cmd_str) orelse usage();

    const input_path = args_it.next() orelse {
        std.debug.print("Missing input file\n", .{});
        usage();
    };

    const extension = std.fs.path.extension(input_path);
    const file_type = file_types.get(extension[1..]) orelse @panic("unrecognized file");
    _ = file_type;

    const input_file = try std.Io.Dir.cwd().openFile(io, input_path, .{ .mode = .read_only });
    defer input_file.close(io);
    var read_buffer: [1024]u8 = undefined;
    var file_reader = input_file.reader(io, &read_buffer);

    const output_path = try std.fmt.allocPrint(gpa, "{s}.{s}", .{
        std.fs.path.stem(input_path),
        switch (cmd) {
            .compile => "zsm",
            .assemble => "zin",
            else => "",
        },
    });
    defer gpa.free(output_path);

    switch (cmd) {
        .compile => {
            var p = compiler.Parser.init(gpa, &file_reader.interface);
            defer p.deinit();
            var st = compiler.SymbolTable.init(gpa);
            defer st.deinit();

            var output_writer = std.Io.Writer.Allocating.init(gpa);
            defer output_writer.deinit();
            var codegen_state = compiler.codegen.Codegen.init(gpa, &output_writer.writer, &st);
            defer codegen_state.deinit();

            const node = try p.parse();
            try codegen_state.genProgram(&p, node.list);

            const asm_code = try output_writer.toOwnedSlice();
            defer gpa.free(asm_code);

            try std.Io.Dir.cwd().writeFile(io, .{
                .sub_path = output_path,
                .data = asm_code,
            });

            std.debug.print("Compiled {s} -> {s}\n", .{ input_path, output_path });
        },
        .assemble => {
            const binary = try assembler.assemble(gpa, &file_reader.interface);
            defer gpa.free(binary);

            try std.Io.Dir.cwd().writeFile(io, .{
                .sub_path = output_path,
                .data = binary,
            });

            std.debug.print("Assembled {s} -> {s}\n", .{ input_path, output_path });
        },
        .run => {
            const size = try file_reader.getSize();
            const program = try file_reader.interface.readAlloc(gpa, size);
            defer gpa.free(program);

            var machine: vm.VM = .init(
                vm.executer.executeInstr,
                vm.encoder.encode,
                vm.encoder.decode,
            );
            const entry = try machine.loadBin(program);
            std.debug.print("Memory:\n", .{});
            for (machine.memory[0..program.len], 0..) |byte, i| {
                std.debug.print("{} ", .{byte});
                if ((i + 1) % 16 == 0) std.debug.print("\n", .{});
            }
            std.debug.print("\n", .{});
            try machine.execute(entry);
            std.debug.print("Registers:\n", .{});
            for (machine.registers, 0..) |reg, i| {
                std.debug.print("r{}: {}\n", .{ i, reg });
            }
        },
    }
}

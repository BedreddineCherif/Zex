const std = @import("std");
const ascii = std.ascii;
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const StaticStringMap = std.StaticStringMap;

const TokenType = enum {
    number,
    symbol,
    string,
    lparan,
    rparan,
    eof,
};

const Lexeme = union(TokenType) {
    number: u64,
    symbol: []const u8,
    string: []const u8,
    lparan,
    rparan,
    eof,

    pub fn format(
        self: Lexeme,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        switch (self) {
            inline else => |payload, tag| {
                switch (@TypeOf(payload)) {
                    []const u8 => _ = try writer.write(payload),
                    u64 => try writer.print("{d}", .{payload}),
                    else => {},
                }
                switch (tag) {
                    .lparan => _ = try writer.write("("),
                    .rparan => _ = try writer.write(")"),
                    else => {},
                }
            },
        }
    }
};

pub const Token = struct {
    lexeme: Lexeme,
    location: struct {
        line: usize,
        col: usize,
    },
};

const Lexer = @This();
arena: std.heap.ArenaAllocator,
reader: *Reader,
line_start: usize = 0,
curr_line: usize = 1,
curr_col: usize = 1,

pub fn init(allocator: Allocator, reader: *Reader) Lexer {
    return .{ .arena = .init(allocator), .reader = reader };
}

pub fn deinit(self: *Lexer) void {
    self.arena.deinit();
}

pub fn nextToken(self: *Lexer) !Token {
    var tok_start = self.curr_col - 1;
    var string_lit = false;
    var number_lit = false;
    const State = enum {
        start,
        symbol,
        end,
        eof,
    };
    return state: switch (State.start) {
        .start => {
            const c = self.reader.peekByte() catch |err| switch (err) {
                error.EndOfStream => continue :state .eof,
                else => return err,
            };
            if (c == '(') {
                self.reader.toss(1);
                self.curr_col += 1;
                break :state .{
                    .lexeme = .lparan,
                    .location = .{ .line = self.curr_line, .col = self.curr_col - 1 },
                };
            }
            if (c == ')') {
                self.reader.toss(1);
                self.curr_col += 1;
                break :state .{
                    .lexeme = .rparan,
                    .location = .{ .line = self.curr_line, .col = self.curr_col - 1 },
                };
            }
            if (c == '\"') {
                self.reader.toss(1);
                self.curr_col += 1;
                string_lit = true;
                continue :state .symbol;
            }
            if (c == '\n') {
                self.reader.toss(1);
                self.line_start = self.reader.seek;
                self.curr_line += 1;
                self.curr_col = 1;
                continue :state .start;
            }
            if (ascii.isWhitespace(c)) {
                self.reader.toss(1);
                self.curr_col += 1;
                continue :state .start;
            }
            if (ascii.isDigit(c)) {
                number_lit = true;
                continue :state .symbol;
            }
            // if (ascii.isAlphabetic(c) or c == '_') continue :state .symbol;
            continue :state .symbol;
            // unreachable;
        },
        .symbol => {
            tok_start = self.curr_col - @as(usize, if (string_lit) 2 else 1);
            while (self.reader.peekByte()) |c| {
                const should_break = if (string_lit) blk: {
                    self.reader.toss(1);
                    self.curr_col += 1;
                    break :blk c == '\"';
                } else if (number_lit)
                    !ascii.isDigit(c)
                else
                    ascii.isWhitespace(c) or c == ')' or c == '(';

                if (should_break) continue :state .end;
                self.reader.toss(1);
                self.curr_col += 1;
                continue;
            } else |err| switch (err) {
                error.EndOfStream => continue :state .end,
                else => return err,
            }
        },
        .end => {
            const line = self.reader.buffer[self.line_start..];
            const str = try self.arena.allocator()
                .dupe(u8, line[tok_start .. self.reader.seek - self.line_start]);

            break :state .{
                .lexeme = if (string_lit) .{ .string = str } else if (number_lit)
                    .{ .number = try std.fmt.parseInt(u64, str, 10) }
                else
                    .{ .symbol = str },
                .location = .{ .line = self.curr_line, .col = tok_start + 1 },
            };
        },
        .eof => {
            break :state .{
                .lexeme = .eof,
                .location = .{ .line = self.curr_line, .col = self.curr_col },
            };
        },
    };
}

const expectEqual = std.testing.expectEqual;
const expectEqualDeep = std.testing.expectEqualDeep;

test "lexer" {
    const allocator = std.testing.allocator;
    const input =
        \\(define x 10 )
    ;
    var reader: Reader = .fixed(input);
    var lexer: Lexer = .init(allocator, &reader);
    defer lexer.deinit();
    while (lexer.nextToken()) |tok| {
        if (tok.lexeme == .eof) break;
    } else |err| return err;
}

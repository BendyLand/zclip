const std = @import("std");
const Alloc = std.mem.Allocator;

pub const INPUT_MAX: comptime_int = 1024;

pub const Command = union(enum) {
    Get: usize,
    Push: []const u8,
    List: ?[]const u8,
    Clear,
    Exit,
    Reset,
    Help,
    Save,
    Load,
    Len,
    Last,
    On,
    Pipe,

    pub fn deinit(self: Command, allocator: std.mem.Allocator) void {
        switch (self) {
            .Push => |val| allocator.free(val),
            .List => |maybe_val| if (maybe_val) |val| allocator.free(val),
            else => {},
        }
    }
};

pub fn parse(raw_input: []const u8, allocator: std.mem.Allocator) !Command {
    const no_nul = std.mem.trimRight(u8, raw_input, "\x00");
    const leading_trimmed = std.mem.trimLeft(u8, no_nul, " \t");
    if (leading_trimmed.len == 0) return error.EmptyCommand;

    // Handle `push` before general whitespace tokenizing so leading spaces
    // and multi-line content in the pushed payload are preserved verbatim.
    if (std.mem.eql(u8, leading_trimmed, "push")) {
        return Command{ .Push = try allocator.dupe(u8, "") };
    }
    if (std.mem.startsWith(u8, leading_trimmed, "push ")) {
        const payload = leading_trimmed["push ".len..];
        return Command{ .Push = try allocator.dupe(u8, payload) };
    }

    const cleaned = std.mem.trimRight(u8, leading_trimmed, " \t\r\n");
    var it = std.mem.tokenizeAny(u8, cleaned, " \t");
    const cmd = it.next() orelse return error.EmptyCommand;

    if (std.mem.eql(u8, "get", cmd)) {
        const index_str = it.next() orelse return error.MissingArgument;
        if (it.next() != null) return error.InvalidArgument;
        const index = try std.fmt.parseInt(usize, index_str, 10);
        return Command{ .Get = index };
    }
    else if (std.mem.eql(u8, "list", cmd)) {
        const rest = std.mem.trim(u8, it.rest(), " \t");
        if (rest.len == 0) {
            return Command{ .List = null };
        }
        else {
            return Command{ .List = try allocator.dupe(u8, rest) };
        }
    }
    else if (std.mem.eql(u8, "clear", cmd) and it.next() == null) return Command.Clear
     else if (std.mem.eql(u8, "exit", cmd) and it.next() == null) return Command.Exit
      else if (std.mem.eql(u8, "help", cmd) and it.next() == null) return Command.Help
       else if (std.mem.eql(u8, "reset", cmd) and it.next() == null) return Command.Reset
        else if (std.mem.eql(u8, "save", cmd) and it.next() == null) return Command.Save
         else if (std.mem.eql(u8, "load", cmd) and it.next() == null) return Command.Load
          else if (std.mem.eql(u8, "len", cmd) and it.next() == null) return Command.Len
           else if (std.mem.eql(u8, "last", cmd) and it.next() == null) return Command.Last
            else if (std.mem.eql(u8, "head", cmd) and it.next() == null) return Command.Last
             else if (std.mem.eql(u8, "on", cmd) and it.next() == null) return Command.On
              else if (std.mem.eql(u8, "pipe", cmd) and it.next() == null) return Command.Pipe
               else return error.UnknownCommand;
}

pub fn toSocketMessage(self: Command, allocator: std.mem.Allocator) ![]u8 {
    return switch (self) {
        .Get => |i| std.fmt.allocPrint(allocator, "get {d}", .{i}),
        .Push => |s| std.fmt.allocPrint(allocator, "push {s}", .{s}),
        .Last => allocator.dupe(u8, "last"),
        .List => |ms| if (ms) |s|
            std.fmt.allocPrint(allocator, "list {s}", .{s})
        else
            allocator.dupe(u8, "list"),
        .Clear => allocator.dupe(u8, "clear"),
        .Exit => allocator.dupe(u8, "exit"),
        .Help => allocator.dupe(u8, "help"),
        .Reset => allocator.dupe(u8, "reset"),
        .Save => allocator.dupe(u8, "save"),
        .Load => allocator.dupe(u8, "load"),
        .Len => allocator.dupe(u8, "len"),
        .On => allocator.dupe(u8, "on"),
        .Pipe => allocator.dupe(u8, "pipe"),
    };
}

pub fn getInput(dest: *[]u8, allocator: Alloc) !void {
    var reader = std.io.getStdIn().reader();
    const buf = try reader.readUntilDelimiterAlloc(allocator, '\n', INPUT_MAX);
    defer Alloc.free(allocator, buf);
    std.mem.copyForwards(u8, dest.*, buf);
}

test "parse preserves leading spaces and multiline content in push" {
    const allocator = std.testing.allocator;
    const c1 = try parse("push   indented\n  second line", allocator);
    defer c1.deinit(allocator);
    try std.testing.expectEqualStrings("  indented\n  second line", c1.Push);

    const c2 = try parse("list -v\n", allocator);
    defer c2.deinit(allocator);
    try std.testing.expectEqualStrings("-v", c2.List.?);

    const msg = try toSocketMessage(.Last, allocator);
    defer allocator.free(msg);
    try std.testing.expectEqualStrings("last", msg);
}

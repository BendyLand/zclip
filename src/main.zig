const std = @import("std");
const cmd = @import("commands.zig");
const daemon = @import("daemon.zig");

const MAX_STDIN_BYTES: usize = 16 * 1024 * 1024;

pub fn main() !void {
    const cli_alloc = std.heap.c_allocator;
    const args = try std.process.argsAlloc(cli_alloc);
    defer std.process.argsFree(cli_alloc, args);

    // auto-detect Wayland from the environment; override with --wayland / --x11.
    var use_wayland = std.posix.getenv("WAYLAND_DISPLAY") != null;
    const is_daemon_mode = blk: {
        if (args.len == 1) break :blk true;
        if (args.len == 2) {
            if (std.mem.eql(u8, args[1], "--wayland")) {
                use_wayland = true;
                break :blk true;
            }
            if (std.mem.eql(u8, args[1], "--x11")) {
                use_wayland = false;
                break :blk true;
            }
        }
        break :blk false;
    };

    if (is_daemon_mode) {
        if (try daemon.safeToStartDaemon()) {
            // No args (or backend flag only) -> run in daemon mode
            daemon.daemonize("/tmp/zclip.log", true) catch |err| {
                std.debug.print("Failed to daemonize: {any}\n", .{err});
                return;
            };
            var gpa = std.heap.GeneralPurposeAllocator(.{}){};
            defer {
                const status = gpa.deinit();
                if (status == .leak) std.debug.print("LEAKS DETECTED\n", .{});
            }
            try daemon.runDaemon(gpa.allocator(), use_wayland);
        }
    }
    else {
        // args given -> run in sender mode
        const arg = try std.mem.join(cli_alloc, " ", args[1..]);
        defer cli_alloc.free(arg);

        var stdin_buf: ?[]u8 = null;
        defer if (stdin_buf) |b| cli_alloc.free(b);

        var parsed_command: ?cmd.Command = null;
        defer if (parsed_command) |c| c.deinit(cli_alloc);

        var command: cmd.Command = undefined;
        if (std.mem.eql(u8, arg, "push")) {
            var stdin_reader = std.io.getStdIn().reader();
            const raw = try stdin_reader.readAllAlloc(cli_alloc, MAX_STDIN_BYTES);
            stdin_buf = raw;
            const value = std.mem.trimRight(u8, raw, " \n");
            command = cmd.Command{ .Push = value };
        }
        else if (std.mem.eql(u8, arg, "pipe")) {
            var stdin_reader = std.io.getStdIn().reader();
            const raw = try stdin_reader.readAllAlloc(cli_alloc, MAX_STDIN_BYTES);
            stdin_buf = raw;
            const value = std.mem.trimRight(u8, raw, " \n");
            daemon.sendCommandToDaemon(.{ .Push = value }) catch |err| {
                std.debug.print("Unable to send `push` command to daemon: {any}\n", .{err});
                std.posix.exit(1);
            };
            return;
        }
        else if (std.mem.eql(u8, arg, "help")) {
            std.debug.print(daemon.HELP_MSG ++ "\n", .{});
            return;
        }
        else {
            command = cmd.parse(arg, cli_alloc) catch |err| {
                const writer = std.io.getStdErr().writer();
                if (err == error.UnknownCommand) {
                    _ = try writer.write("Unknown command. To see a list of valid commands, please run `zclip help`.\n");
                }
                else {
                    std.debug.print("Unable to send command to daemon: {any}\n", .{err});
                }
                std.posix.exit(1);
            };
            parsed_command = command;
        }

        daemon.sendCommandToDaemon(command) catch |err| {
            const writer = std.io.getStdErr().writer();
            if (err == error.FileNotFound) {
                if (command == .On) {
                    _ = try writer.write("false\n\n");
                    return;
                }
                _ = try writer.write("Daemon not running. Please run `zclip` with no arguments to start it.\n");
            }
            else if (err == error.ConnectionRefused) {
                _ = try writer.write("Daemon crashed at some point.\nPlease manually remove `/tmp/zclip.sock` to restore functionality.\nYou may also check `/tmp/zclip.log` to see what happened.\n");
            }
            else {
                std.debug.print("Unable to send command to daemon: {any}\n", .{err});
            }
            std.posix.exit(1);
        };
    }
}

test {
    _ = @import("commands.zig");
    _ = @import("storage.zig");
    _ = @import("daemon.zig");
    _ = @import("wayland.zig");
}

const std = @import("std");
const cb = @import("clipboard.zig");
const wl = @import("wayland.zig");
const storage = @import("storage.zig");
const cmd = @import("commands.zig");
const os = std.os;
const fs = std.fs;

pub const HELP_MSG =
    \\Welcome to the zclip help menu!
    \\Run `zclip` with no arguments to start the daemon.
    \\Once running, it continuously monitors the system clipboard and tracks new entries automatically.
    \\
    \\Available commands:
    \\  push <entry>     - Manually add an entry to the clipboard.
    \\  pipe             - Like `push`, but specifically for use in a pipe; automatically updates the system clipboard.
    \\                     (Note: `zclip pipe <entry>` will not work; it is *only* for use in pipes.)
    \\  get  <number>    - Set your system clipboard to the contents of a saved entry.
    \\                     (Tip: use `zclip list` to see entry numbers.)
    \\  last             - Alias for getting the most recently saved value.
    \\  list [flag]      - Print all currently saved entries; including a flag will show full entries.
    \\                     (Valid flags: -v, --verbose, full, all.)
    \\  len              - Print the number of saved entries.
    \\  on               - Prints whether or not the daemon is already running.
    \\  save             - Save all currently saved entries to persistent storage.
    \\                     (stored in $XDG_DATA_HOME/zclip/zclip.db or ~/.local/share/zclip/zclip.db)
    \\  load             - Load saved entries from persistent storage into memory.
    \\  clear            - Remove all saved items from the list.
    \\                     (Note: the current system clipboard becomes the new first entry.)
    \\  reset            - Empties both the system clipboard *and* the saved list.
    \\  help             - Print this help menu.
    \\  exit             - Shut down the daemon and wipe all saved entries.
    \\
    \\Troubleshooting:
    \\  If commands fail, the daemon may have crashed or exited uncleanly.
    \\  - Remove `/tmp/zclip.sock` manually
    \\  - Restart the daemon by running `zclip` again
    \\  - Check `/tmp/zclip.log` for logs
    \\
;

const MAX_SOCKET_MSG_BYTES: usize = 16 * 1024 * 1024;
const MAX_CLIPBOARD_ENTRY_BYTES: usize = storage.MAX_CLIPBOARD_ENTRY_BYTES;

var shutdown_requested = std.atomic.Value(bool).init(false);
var daemon_listener_fd: std.posix.fd_t = -1;

fn handleShutdownSignal(_: c_int) callconv(.C) void {
    shutdown_requested.store(true, .release);
}

fn ignoreSignal(_: c_int) callconv(.C) void {}

const sockaddr_un = extern struct {
    family: std.posix.sa_family_t,
    path: [108]u8,
};

const SockTimeval = extern struct {
    sec: isize,
    usec: isize,
};

fn makeSockAddrUn(path: []const u8) sockaddr_un {
    var addr = std.mem.zeroInit(sockaddr_un, .{});
    addr.family = std.posix.AF.UNIX;
    std.mem.copyForwards(u8, addr.path[0..path.len], path);
    return addr;
}

fn configureSocketTimeouts(fd: std.posix.fd_t, seconds: isize) void {
    const tv = SockTimeval{ .sec = seconds, .usec = 0 };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
}

fn writeAllFd(fd: std.posix.fd_t, data: []const u8) !void {
    var written: usize = 0;
    while (written < data.len) {
        const n = try std.posix.write(fd, data[written..]);
        if (n == 0) return error.BrokenPipe;
        written += n;
    }
}

fn writeAllSocketQuiet(fd: std.posix.fd_t, data: []const u8) void {
    writeAllFd(fd, data) catch |err| {
        std.debug.print("Socket write error: {any}\n", .{err});
    };
}

fn readRequestFromSocket(fd: std.posix.fd_t, buf: *std.ArrayList(u8)) !void {
    buf.clearRetainingCapacity();
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = std.posix.read(fd, &chunk) catch |err| switch (err) {
            error.WouldBlock => {
                // If a raw socket client sent a command without `shutdown(.send)`,
                // process what already arrived instead of dropping the request.
                if (buf.items.len > 0) break;
                return err;
            },
            else => return err,
        };
        if (n == 0) break;
        if (buf.items.len + n > MAX_SOCKET_MSG_BYTES) {
            return error.StreamTooLong;
        }
        try buf.appendSlice(chunk[0..n]);
    }
}

pub fn isValidClipboardText(text: []const u8) bool {
    return storage.isValidClipboardText(text);
}

fn writeSanitizedForTerminal(writer: anytype, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const b = text[i];
        if (b == 0x1b) {
            // Skip CSI escape sequences (\x1b[...<final>) so `zclip list` never
            // scrambles the user's terminal when an entry contains ANSI codes.
            if (i + 1 < text.len and text[i + 1] == '[') {
                i += 2;
                while (i < text.len and (text[i] < 0x40 or text[i] > 0x7e)) : (i += 1) {}
                continue;
            }
            continue;
        }
        if (b == '\r') {
            if (i + 1 < text.len and text[i + 1] == '\n') continue;
            try writer.writeByte(' ');
            continue;
        }
        try writer.writeByte(b);
    }
}

/// Process all complete `\x00`-terminated entries currently buffered in `wl_accum`.
/// If an entry exceeds `MAX_CLIPBOARD_ENTRY_BYTES`, `discard_until_nul` stays set until
/// its terminating `\x00` arrives so its trailing bytes are never stored as a partial entry.
pub fn consumeWaylandAccum(
    wl_accum: *std.ArrayList(u8),
    discard_until_nul: *bool,
    master: *storage.MasterList,
    tray: *storage.Tray,
) !void {
    var offset: usize = 0;
    var modified = false;
    defer {
        if (offset > 0) {
            const leftover = wl_accum.items[offset..];
            std.mem.copyForwards(u8, wl_accum.items[0..leftover.len], leftover);
            wl_accum.shrinkRetainingCapacity(leftover.len);
        }
        if (wl_accum.items.len > MAX_CLIPBOARD_ENTRY_BYTES) {
            discard_until_nul.* = true;
            wl_accum.clearAndFree();
        }
        else if (wl_accum.items.len == 0 and wl_accum.capacity > 64 * 1024) {
            wl_accum.clearAndFree();
        }
    }

    if (discard_until_nul.*) {
        if (std.mem.indexOfScalar(u8, wl_accum.items, 0)) |first_nul| {
            offset = first_nul + 1;
            discard_until_nul.* = false;
        }
        else {
            wl_accum.clearAndFree();
            return;
        }
    }

    while (std.mem.indexOfScalarPos(u8, wl_accum.items, offset, 0)) |null_pos| {
        const chunk = wl_accum.items[offset..null_pos];
        offset = null_pos + 1;
        const text = std.mem.trimRight(u8, chunk, "\r\n");
        if (text.len > 0 and isValidClipboardText(text) and !master.items.contains(text)) {
            try master.add(text);
            modified = true;
        }
    }

    if (modified) {
        try master.updateTray(tray);
    }
}

fn stopWatcher(watcher: *std.process.Child) void {
    const pid = watcher.id;
    const rc = std.c.waitpid(pid, null, std.c.W.NOHANG);
    if (rc == 0) {
        std.posix.kill(pid, std.posix.SIG.TERM) catch {};
        while (true) {
            const wrc = std.c.waitpid(pid, null, 0);
            if (wrc >= 0) break;
            if (std.posix.errno(wrc) != .INTR) break;
        }
    }
    if (watcher.stdout) |stdout| {
        stdout.close();
        watcher.stdout = null;
    }
}

pub fn runDaemon(allocator: std.mem.Allocator, use_wayland: bool) !void {
    shutdown_requested.store(false, .release);
    _ = cb.c.signal(cb.c.SIGTERM, handleShutdownSignal);
    _ = cb.c.signal(cb.c.SIGINT, handleShutdownSignal);
    _ = cb.c.signal(cb.c.SIGPIPE, ignoreSignal);

    // Initialise whichever backend we need.
    var clipboard: ?cb.ClipboardContext = if (!use_wayland) try cb.ClipboardContext.init()
     else null;
    defer if (clipboard) |*ctx| ctx.deinit();

    var watcher: ?std.process.Child = if (use_wayland) try wl.spawnWatcher(allocator)
     else null;
    defer if (watcher) |*w| stopWatcher(w);

    var active_wl_copy: ?std.posix.pid_t = null;
    defer wl.stopActiveCopy(&active_wl_copy);

    var tray = storage.Tray.init(allocator);
    defer tray.deinit();
    var master = storage.MasterList.init(allocator);
    defer master.deinit();

    const socket_path = "/tmp/zclip.sock";
    const listener_fd = try std.posix.socket(
        std.posix.AF.UNIX,
        std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC,
        0,
    );
    daemon_listener_fd = listener_fd;
    defer {
        daemon_listener_fd = -1;
        std.posix.close(listener_fd);
    }
    const sockaddr = makeSockAddrUn(socket_path);
    const sockaddr_ptr = @as(*const std.posix.sockaddr, @ptrCast(&sockaddr));
    const sockaddr_len = @as(std.posix.socklen_t, @intCast(@sizeOf(sockaddr_un)));
    try std.posix.bind(listener_fd, sockaddr_ptr, sockaddr_len);
    defer fs.cwd().deleteFile(socket_path) catch {};
    try std.posix.listen(listener_fd, 16);
    std.debug.print("Daemon listening on {s} (backend: {s}, pid: {d})\n", .{
        socket_path,
        if (use_wayland) "wayland"
         else "x11",
        std.os.linux.getpid(),
    });

    // X11-only: set up XFixes selection-change notifications.
    var xfixes_event_base: c_int = 0;
    var xfixes_error_base: c_int = 0;
    var clipboard_atom: cb.c.Atom = 0;
    var last_clip_owner: cb.c.Window = 0;
    var last_poll = try std.time.Instant.now();

    if (!use_wayland) {
        if (cb.c.XFixesQueryExtension(clipboard.?.display, &xfixes_event_base, &xfixes_error_base) == 0) {
            return error.XFixesNotAvailable;
        }
        clipboard_atom = cb.c.XInternAtom(clipboard.?.display, "CLIPBOARD", 0);
        cb.c.XFixesSelectSelectionInput(
            clipboard.?.display,
            clipboard.?.window,
            clipboard_atom,
            cb.c.XFixesSetSelectionOwnerNotifyMask,
        );
    }

    // fd[0] is the X11 display connection (X11) or the wl-paste --watch pipe (Wayland).
    const monitor_fd: i32 = if (use_wayland)
        @intCast(watcher.?.stdout.?.handle)
    else
        cb.c.XConnectionNumber(clipboard.?.display);

    if (use_wayland) {
        const flags = try std.posix.fcntl(monitor_fd, std.posix.F.GETFL, 0);
        const nonblock_flag: usize = @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }));
        _ = try std.posix.fcntl(monitor_fd, std.posix.F.SETFL, flags | nonblock_flag);
    }

    const POLLIN: i16 = 0x001;
    const POLLERR: i16 = 0x008;
    const POLLHUP: i16 = 0x010;
    const POLLNVAL: i16 = 0x020;
    const PollFd = cb.c.struct_pollfd;
    var poll_fds: [2]PollFd = .{
        .{ .fd = monitor_fd, .events = POLLIN, .revents = 0 },
        .{ .fd = listener_fd, .events = POLLIN, .revents = 0 },
    };

    var wl_accum = std.ArrayList(u8).init(allocator);
    defer wl_accum.deinit();
    var wl_discard_until_nul = false;

    var req_buf = std.ArrayList(u8).init(allocator);
    defer req_buf.deinit();

    const EINTR = 4;
    while (!shutdown_requested.load(.acquire)) {
        if (use_wayland) {
            wl.reapFinishedCopy(&active_wl_copy);
        }

        poll_fds[0].revents = 0;
        poll_fds[1].revents = 0;
        const ready = blk: {
            while (true) {
                const rc = cb.c.poll(&poll_fds, poll_fds.len, 100);
                if (rc >= 0) break :blk rc;
                if (shutdown_requested.load(.acquire)) return;
                const errno = std.posix.errno(rc);
                if (@intFromEnum(errno) == EINTR) {
                    continue;
                }
                std.debug.print("poll() failed with errno {}: {any}\n", .{ errno, errno });
                return error.PollFailed;
            }
        };

        if (shutdown_requested.load(.acquire)) break;
        const now = try std.time.Instant.now();

        // Handle monitor fd events (including POLLHUP/POLLERR when pipe writer closes).
        if (ready > 0 and (poll_fds[0].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL) != 0)) {
            if (use_wayland) {
                var read_buf: [64 * 1024]u8 = undefined;
                var watcher_exited = false;
                while (true) {
                    const n = std.posix.read(monitor_fd, &read_buf) catch |err| switch (err) {
                        error.WouldBlock => break,
                        else => {
                            std.debug.print("Wayland pipe read failed: {any}\n", .{err});
                            watcher_exited = true;
                            break;
                        },
                    };
                    if (n == 0) {
                        watcher_exited = true;
                        break;
                    }
                    var slice: []const u8 = read_buf[0..n];
                    if (wl_discard_until_nul) {
                        if (std.mem.indexOfScalar(u8, slice, 0)) |nul_pos| {
                            wl_discard_until_nul = false;
                            slice = slice[nul_pos + 1 ..];
                        }
                        else {
                            continue;
                        }
                    }
                    if (slice.len > 0) {
                        wl_accum.appendSlice(slice) catch |err| {
                            std.debug.print("Failed to buffer Wayland clipboard data: {any}\n", .{err});
                            wl_accum.clearAndFree();
                            if (std.mem.lastIndexOfScalar(u8, slice, 0)) |last_nul| {
                                wl_discard_until_nul = false;
                                wl_accum.appendSlice(slice[last_nul + 1 ..]) catch {
                                    wl_accum.clearAndFree();
                                    wl_discard_until_nul = true;
                                };
                            }
                            else {
                                wl_discard_until_nul = true;
                            }
                            break;
                        };
                    }
                }

                consumeWaylandAccum(&wl_accum, &wl_discard_until_nul, &master, &tray) catch |err| {
                    std.debug.print("Failed to store Wayland clipboard entry: {any}\n", .{err});
                };

                if (watcher_exited) {
                    std.debug.print("wl-paste watcher exited, shutting down daemon\n", .{});
                    break;
                }
            }
            else {
                if (poll_fds[0].revents & (POLLERR | POLLHUP | POLLNVAL) != 0) {
                    std.debug.print("X11 display connection closed, shutting down daemon\n", .{});
                    break;
                }
                var event: cb.c.XEvent = undefined;
                while (cb.c.XPending(clipboard.?.display) > 0) {
                    _ = cb.c.XNextEvent(clipboard.?.display, &event);
                    if (event.type == xfixes_event_base + cb.c.XFixesSelectionNotify) {
                        const current_owner = cb.c.XGetSelectionOwner(clipboard.?.display, clipboard_atom);
                        if (current_owner != last_clip_owner and current_owner != 0) {
                            last_clip_owner = current_owner;
                            const polled = clipboard.?.captureClipboard(&allocator) catch null;
                            if (polled) |text| {
                                defer allocator.free(text);
                                if (text.len > 0 and isValidClipboardText(text) and !master.items.contains(text)) {
                                    master.add(text) catch |err| {
                                        std.debug.print("Failed to add X11 clipboard entry: {any}\n", .{err});
                                        continue;
                                    };
                                    master.updateTray(&tray) catch |err| {
                                        std.debug.print("Failed to update tray: {any}\n", .{err});
                                    };
                                }
                            }
                        }
                    }
                }
            }
        }

        // X11-only fallback polling.
        if (!use_wayland and now.since(last_poll) >= std.time.ns_per_s) {
            last_poll = now;
            const polled = clipboard.?.captureClipboard(&allocator) catch null;
            defer if (polled) |text| allocator.free(text);
            if (polled) |text| {
                if (text.len > 0 and isValidClipboardText(text) and !master.items.contains(text)) {
                    master.add(text) catch |err| {
                        std.debug.print("Failed to add polled X11 entry: {any}\n", .{err});
                    };
                    master.updateTray(&tray) catch |err| {
                        std.debug.print("Failed to update tray: {any}\n", .{err});
                    };
                }
            }
        }

        // Handle socket commands without letting a bad client request kill the daemon.
        if (ready > 0 and (poll_fds[1].revents & POLLIN != 0)) {
            const conn_fd = std.posix.accept(listener_fd, null, null, std.posix.SOCK.CLOEXEC) catch |err| {
                std.debug.print("accept() failed: {any}\n", .{err});
                continue;
            };
            defer std.posix.close(conn_fd);
            configureSocketTimeouts(conn_fd, 2);

            readRequestFromSocket(conn_fd, &req_buf) catch |err| {
                std.debug.print("Failed reading client request: {any}\n", .{err});
                writeAllSocketQuiet(conn_fd, "ERR Failed to read command\n");
                continue;
            };
            if (req_buf.items.len == 0) continue;

            const command = cmd.parse(req_buf.items, allocator) catch {
                writeAllSocketQuiet(conn_fd, "ERR Invalid Command\n");
                continue;
            };
            defer command.deinit(allocator);

            const action = handleCommand(
                command,
                &master,
                &tray,
                conn_fd,
                allocator,
                use_wayland,
                &active_wl_copy,
            ) catch |err| blk: {
                std.debug.print("Error handling command: {any}\n", .{err});
                writeAllSocketQuiet(conn_fd, "ERR Internal daemon error\n");
                break :blk CommandAction.keep_running;
            };

            if (req_buf.capacity > 64 * 1024) {
                req_buf.clearAndFree();
            }

            if (action == .exit_daemon) break;
        }
    }
}

pub fn daemonize(log_path: []const u8, redirect_stdout: bool) !void {
    const fork_result = try std.posix.fork();
    if (fork_result < 0) return error.ForkFailed;
    if (fork_result > 0) std.posix.exit(0); // Parent exits

    _ = std.os.linux.setsid();

    if (fs.cwd().openFile("/dev/null", .{ .mode = .read_only })) |devnull| {
        defer devnull.close();
        std.posix.dup2(devnull.handle, std.io.getStdIn().handle) catch {};
    }
    else |_| {}

    const file = try std.fs.cwd().createFile(log_path, .{
        .truncate = true,
        .read = true,
    });
    const fd = file.handle;
    try std.posix.dup2(fd, std.io.getStdErr().handle);
    if (redirect_stdout) {
        try std.posix.dup2(fd, std.io.getStdOut().handle);
    }
    if (fd > 2) {
        file.close();
    }

    try std.posix.chdir("/");
}

pub const CommandAction = enum {
    keep_running,
    exit_daemon,
};

fn setSystemClipboard(
    val: []const u8,
    conn_fd: std.posix.fd_t,
    allocator: std.mem.Allocator,
    use_wayland: bool,
    active_wl_copy: *?std.posix.pid_t,
) !void {
    if (use_wayland) {
        wl.setClipboard(allocator, val, active_wl_copy) catch |err| {
            std.debug.print("wl-copy failed: {any}\n", .{err});
        };
    }
    else {
        const pid = try std.posix.fork();
        if (pid == 0) {
            std.posix.close(conn_fd);
            if (daemon_listener_fd >= 0) {
                std.posix.close(daemon_listener_fd);
            }
            try daemonize("/tmp/zclip-set.log", false);
            var cb2 = try cb.ClipboardContext.init();
            defer cb2.deinit();
            try cb.ClipboardContext.setClipboard(&cb2, val);
            std.posix.exit(0);
        }
        // Reap the intermediate fork immediately (daemonize exits it right away).
        while (true) {
            const wrc = std.c.waitpid(pid, null, 0);
            if (wrc >= 0) break;
            if (std.posix.errno(wrc) != .INTR) break;
        }
    }
}

fn executeGet(
    idx: usize,
    master: *storage.MasterList,
    tray: *storage.Tray,
    conn_fd: std.posix.fd_t,
    allocator: std.mem.Allocator,
    use_wayland: bool,
    active_wl_copy: *?std.posix.pid_t,
) !void {
    if (tray.items.items.len != master.items.count()) {
        try master.updateTray(tray);
    }
    if (tray.items.items.len == 0) {
        writeAllSocketQuiet(conn_fd, "ERR No items in tray\n");
        return;
    }
    const clamped = if (idx == 0) 1
     else @min(idx, tray.items.items.len);
    const val = tray.items.items[clamped - 1];
    writeAllSocketQuiet(conn_fd, val);
    writeAllSocketQuiet(conn_fd, "\n");
    try setSystemClipboard(val, conn_fd, allocator, use_wayland, active_wl_copy);
}

pub fn handleCommand(
    command: cmd.Command,
    master: *storage.MasterList,
    tray: *storage.Tray,
    conn_fd: std.posix.fd_t,
    allocator: std.mem.Allocator,
    use_wayland: bool,
    active_wl_copy: *?std.posix.pid_t,
) !CommandAction {
    switch (command) {
        .Push => |val| {
            if (val.len == 0 or !isValidClipboardText(val)) {
                writeAllSocketQuiet(conn_fd, "ERR Invalid UTF-8 clipboard entry\n");
                return .keep_running;
            }
            try master.push(val);
            try master.updateTray(tray);
            try executeGet(tray.items.items.len, master, tray, conn_fd, allocator, use_wayland, active_wl_copy);
        },
        .List => |maybeVal| {
            var showAll = false;
            if (maybeVal) |val| {
                const eql = std.mem.eql;
                if (eql(u8, val, "-v") or
                    eql(u8, val, "--verbose") or
                    eql(u8, val, "full") or
                    eql(u8, val, "all"))
                {
                    showAll = true;
                }
            }

            try master.updateTray(tray);
            var out = std.ArrayList(u8).init(allocator);
            defer out.deinit();
            const writer = out.writer();

            const maxLines: usize = 10;
            for (tray.items.items, 0..) |item, i| {
                if (showAll) {
                    try writer.print("{d}: ", .{i + 1});
                    try writeSanitizedForTerminal(writer, item);
                    try writer.writeByte('\n');
                    continue;
                }

                var line_it = std.mem.splitScalar(u8, item, '\n');
                var limited_lines = std.ArrayList([]const u8).init(allocator);
                defer limited_lines.deinit();

                var total_lines: usize = 0;
                while (line_it.next()) |line| {
                    total_lines += 1;
                    if (limited_lines.items.len < maxLines) {
                        try limited_lines.append(line);
                    }
                }

                if (total_lines > maxLines) {
                    const head = try std.mem.join(allocator, "\n", limited_lines.items);
                    defer allocator.free(head);
                    try writer.print("{d}: ", .{i + 1});
                    try writeSanitizedForTerminal(writer, head);
                    try writer.print("\n({d} more lines...)\n", .{total_lines - maxLines});
                }
                else {
                    try writer.print("{d}: ", .{i + 1});
                    try writeSanitizedForTerminal(writer, item);
                    try writer.writeByte('\n');
                }
            }
            writeAllSocketQuiet(conn_fd, out.items);
        },
        .Get => |idx| {
            try executeGet(idx, master, tray, conn_fd, allocator, use_wayland, active_wl_copy);
        },
        .Pipe => {
            // Handled on the CLI side in main.zig.
        },
        .Clear => {
            master.clear(tray);
            writeAllSocketQuiet(conn_fd, "OK Cleared\n");
        },
        .Exit => {
            writeAllSocketQuiet(conn_fd, "Goodbye\n");
            std.debug.print("Shutting down zclip daemon\n", .{});
            return .exit_daemon;
        },
        .Help => {
            writeAllSocketQuiet(conn_fd, HELP_MSG);
        },
        .On => {
            writeAllSocketQuiet(conn_fd, "true\n");
        },
        .Len => {
            if (tray.items.items.len != master.items.count()) {
                try master.updateTray(tray);
            }
            const msg = try std.fmt.allocPrint(allocator, "{d}\n", .{tray.items.items.len});
            defer allocator.free(msg);
            writeAllSocketQuiet(conn_fd, msg);
        },
        .Reset => {
            if (use_wayland) {
                wl.clearClipboard(allocator, active_wl_copy);
            }
            else {
                try setSystemClipboard("", conn_fd, allocator, false, active_wl_copy);
            }
            master.clear(tray);
            writeAllSocketQuiet(conn_fd, "OK Reset\n");
        },
        .Last => {
            if (tray.items.items.len != master.items.count()) {
                try master.updateTray(tray);
            }
            try executeGet(tray.items.items.len, master, tray, conn_fd, allocator, use_wayland, active_wl_copy);
        },
        .Save => {
            var db = storage.DB.initForSave(allocator) catch {
                writeAllSocketQuiet(conn_fd, "ERR Unable to open persistent storage\n");
                return .keep_running;
            };
            defer db.deinit();
            db.saveEntries(master) catch {
                writeAllSocketQuiet(conn_fd, "ERR Unable to create persistent storage\n");
                return .keep_running;
            };
            writeAllSocketQuiet(conn_fd, "OK\n");
        },
        .Load => {
            var db = storage.DB.initForLoad(allocator) catch {
                writeAllSocketQuiet(conn_fd, "ERR No saved entries found\n");
                return .keep_running;
            };
            defer db.deinit();
            db.loadEntries(master, tray, allocator) catch {
                writeAllSocketQuiet(conn_fd, "ERR No saved entries found\n");
                return .keep_running;
            };
            writeAllSocketQuiet(conn_fd, "OK\n");
        },
    }
    return .keep_running;
}

pub fn safeToStartDaemon() !bool {
    const sock_path = "/tmp/zclip.sock";
    const stat_result = std.fs.cwd().statFile(sock_path);
    if (stat_result) |res| {
        std.debug.print("zclip daemon is already running or crashed uncleanly: {any}\n", .{res});
        return false;
    }
    else |err| {
        if (err != error.FileNotFound) return false;
        return true;
    }
}

pub fn sendCommandToDaemon(command: cmd.Command) !void {
    const alloc = std.heap.c_allocator;
    const socket_path = "/tmp/zclip.sock";

    const fd = try std.posix.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer std.posix.close(fd);
    configureSocketTimeouts(fd, 10);

    const sockaddr = makeSockAddrUn(socket_path);
    const sockaddr_ptr = @as(*const std.posix.sockaddr, @ptrCast(&sockaddr));
    const sockaddr_len = @as(std.posix.socklen_t, @intCast(@sizeOf(sockaddr_un)));

    try std.posix.connect(fd, sockaddr_ptr, sockaddr_len);

    const msg = try cmd.toSocketMessage(command, alloc);
    defer alloc.free(msg);
    try writeAllFd(fd, msg);
    std.posix.shutdown(fd, .send) catch {};

    var response = std.ArrayList(u8).init(alloc);
    defer response.deinit();
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try std.posix.read(fd, &buf);
        if (n == 0) break;
        try response.appendSlice(buf[0..n]);
    }
    std.debug.print("Daemon responded:\n{s}\n", .{response.items});
}

test "consumeWaylandAccum handles partial reads, multiple frames, and rejects invalid UTF-8" {
    const allocator = std.testing.allocator;
    var master = storage.MasterList.init(allocator);
    defer master.deinit();
    var tray = storage.Tray.init(allocator);
    defer tray.deinit();
    var wl_accum = std.ArrayList(u8).init(allocator);
    defer wl_accum.deinit();
    var wl_discard_until_nul = false;

    // Partial chunk without trailing NUL should remain buffered.
    try wl_accum.appendSlice("hello ");
    try consumeWaylandAccum(&wl_accum, &wl_discard_until_nul, &master, &tray);
    try std.testing.expectEqual(@as(usize, 0), tray.items.items.len);

    // Finish first entry, include invalid UTF-8 binary entry and \x01-marked UTF-16/NUL entry, and start a valid entry.
    try wl_accum.appendSlice("world\r\n\x00\x89PNG\xff\xfe\x00h\x01i\x01\x00second\x00partial");
    try consumeWaylandAccum(&wl_accum, &wl_discard_until_nul, &master, &tray);

    try std.testing.expectEqual(@as(usize, 2), tray.items.items.len);
    try std.testing.expectEqualStrings("hello world", tray.items.items[0]);
    try std.testing.expectEqualStrings("second", tray.items.items[1]);
    try std.testing.expectEqualStrings("partial", wl_accum.items);
    try std.testing.expect(!wl_discard_until_nul);

    // Simulate oversized frame discard: trailing fragment before `\x00` must be dropped, not stored.
    wl_accum.clearRetainingCapacity();
    wl_discard_until_nul = true;
    try wl_accum.appendSlice("tail-of-oversized-entry");
    try consumeWaylandAccum(&wl_accum, &wl_discard_until_nul, &master, &tray);
    try std.testing.expect(wl_discard_until_nul);
    try std.testing.expectEqual(@as(usize, 2), tray.items.items.len);

    try wl_accum.appendSlice("-still-tail\x00clean-after-oversized\x00");
    try consumeWaylandAccum(&wl_accum, &wl_discard_until_nul, &master, &tray);
    try std.testing.expect(!wl_discard_until_nul);
    try std.testing.expectEqual(@as(usize, 3), tray.items.items.len);
    try std.testing.expectEqualStrings("clean-after-oversized", tray.items.items[2]);
}

test "handleCommand handles empty tray get/last, clear, and large list without leaks or underflow" {
    const allocator = std.testing.allocator;
    var master = storage.MasterList.init(allocator);
    defer master.deinit();
    var tray = storage.Tray.init(allocator);
    defer tray.deinit();
    var active_wl_copy: ?std.posix.pid_t = null;

    const pipe_fds = try std.posix.pipe();
    defer std.posix.close(pipe_fds[0]);
    defer std.posix.close(pipe_fds[1]);

    // Empty tray `.Get` and `.Last` must not underflow or panic.
    _ = try handleCommand(.{ .Get = 0 }, &master, &tray, pipe_fds[1], allocator, true, &active_wl_copy);
    _ = try handleCommand(.Last, &master, &tray, pipe_fds[1], allocator, true, &active_wl_copy);

    var read_buf: [256]u8 = undefined;
    const n = try std.posix.read(pipe_fds[0], &read_buf);
    try std.testing.expectEqualStrings("ERR No items in tray\nERR No items in tray\n", read_buf[0..n]);

    // Populate entries and verify `.List` + `.Clear` keep memory valid.
    try master.add("item-one");
    try master.add("item-two");
    _ = try handleCommand(.{ .List = null }, &master, &tray, pipe_fds[1], allocator, true, &active_wl_copy);
    const n2 = try std.posix.read(pipe_fds[0], &read_buf);
    try std.testing.expectEqualStrings("1: item-one\n2: item-two\n", read_buf[0..n2]);

    _ = try handleCommand(.Clear, &master, &tray, pipe_fds[1], allocator, true, &active_wl_copy);
    const n3 = try std.posix.read(pipe_fds[0], &read_buf);
    try std.testing.expectEqualStrings("OK Cleared\n", read_buf[0..n3]);
    try std.testing.expectEqual(@as(usize, 0), tray.items.items.len);
}

test "handleCommand Push promotes existing entry and updates tray order for pipe/last" {
    const allocator = std.testing.allocator;
    var master = storage.MasterList.init(allocator);
    defer master.deinit();
    var tray = storage.Tray.init(allocator);
    defer tray.deinit();
    var active_wl_copy: ?std.posix.pid_t = null;
    defer wl.stopActiveCopy(&active_wl_copy);

    const pipe_fds = try std.posix.pipe2(.{ .CLOEXEC = true });
    defer std.posix.close(pipe_fds[0]);
    defer std.posix.close(pipe_fds[1]);

    var read_buf: [256]u8 = undefined;

    _ = try handleCommand(.{ .Push = "test" }, &master, &tray, pipe_fds[1], allocator, true, &active_wl_copy);
    const n1 = try std.posix.read(pipe_fds[0], &read_buf);
    try std.testing.expectEqualStrings("test\n", read_buf[0..n1]);

    _ = try handleCommand(.{ .Push = "test2" }, &master, &tray, pipe_fds[1], allocator, true, &active_wl_copy);
    const n2 = try std.posix.read(pipe_fds[0], &read_buf);
    try std.testing.expectEqualStrings("test2\n", read_buf[0..n2]);

    _ = try handleCommand(.{ .Push = "test" }, &master, &tray, pipe_fds[1], allocator, true, &active_wl_copy);
    const n3 = try std.posix.read(pipe_fds[0], &read_buf);
    try std.testing.expectEqualStrings("test\n", read_buf[0..n3]);

    _ = try handleCommand(.{ .List = null }, &master, &tray, pipe_fds[1], allocator, true, &active_wl_copy);
    const n4 = try std.posix.read(pipe_fds[0], &read_buf);
    try std.testing.expectEqualStrings("1: test2\n2: test\n", read_buf[0..n4]);

    _ = try handleCommand(.Last, &master, &tray, pipe_fds[1], allocator, true, &active_wl_copy);
    const n5 = try std.posix.read(pipe_fds[0], &read_buf);
    try std.testing.expectEqualStrings("test\n", read_buf[0..n5]);
}

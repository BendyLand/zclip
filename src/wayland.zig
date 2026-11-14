const std = @import("std");

/// Spawn `wl-paste --type text --watch` with a null-byte separator between entries.
/// Restricting to `--type text` prevents binary clipboard payloads (images, PDFs, etc.)
/// from flooding the stream with arbitrary bytes and embedded NULs.
/// Checking `CLIPBOARD_STATE=data` skips `nil`, `clear`, and `sensitive` states, and
/// `tr -d '\000'` strips any stray embedded NULs so `\x00` framing never desynchronizes.
pub fn spawnWatcher(allocator: std.mem.Allocator) !std.process.Child {
    var child = std.process.Child.init(
        &.{
            "wl-paste",
            "--type",
            "text",
            "--watch",
            "sh",
            "-c",
            "[ \"${CLIPBOARD_STATE:-data}\" = data ] && { tr -d '\\000'; printf '\\000'; }",
        },
        allocator,
    );
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;
    try child.spawn();
    return child;
}

/// Non-blocking check to reap `active_pid` if the previous `wl-copy` has already exited
/// (for instance, after another application took over the Wayland selection).
pub fn reapFinishedCopy(active_pid: *?std.posix.pid_t) void {
    if (active_pid.*) |pid| {
        const rc = std.c.waitpid(pid, null, std.c.W.NOHANG);
        if (rc != 0) {
            active_pid.* = null;
        }
    }
}

/// Terminate and reap the currently tracked `wl-copy` process, if any.
pub fn stopActiveCopy(active_pid: *?std.posix.pid_t) void {
    if (active_pid.*) |pid| {
        const rc = std.c.waitpid(pid, null, std.c.W.NOHANG);
        if (rc == 0) {
            std.posix.kill(pid, std.posix.SIG.TERM) catch {};
            while (true) {
                const wrc = std.c.waitpid(pid, null, 0);
                if (wrc >= 0) break;
                if (std.posix.errno(wrc) != .INTR) break;
            }
        }
        active_pid.* = null;
    }
}

/// Spawn `wl-copy --foreground --type text/plain` with the given text and record its PID.
/// Running in `--foreground` avoids `wl-copy`'s internal double-fork so we track the real
/// selection-serving process, reap it without PID-reuse hazards, and avoid `xdg-mime`
/// misclassifying plain text snippets as binary MIME types.
pub fn setClipboard(
    allocator: std.mem.Allocator,
    text: []const u8,
    active_pid: *?std.posix.pid_t,
) !void {
    stopActiveCopy(active_pid);
    var child = std.process.Child.init(
        &.{ "wl-copy", "--foreground", "--type", "text/plain" },
        allocator,
    );
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    try child.spawn();
    active_pid.* = child.id;
    if (child.stdin) |stdin| {
        stdin.writeAll(text) catch {};
        stdin.close();
        child.stdin = null;
    }
}

/// Clear the Wayland clipboard selection and stop any active `wl-copy` child.
pub fn clearClipboard(allocator: std.mem.Allocator, active_pid: *?std.posix.pid_t) void {
    stopActiveCopy(active_pid);
    var child = std.process.Child.init(&.{ "wl-copy", "--clear" }, allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    _ = child.spawnAndWait() catch {};
}

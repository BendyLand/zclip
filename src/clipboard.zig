const std = @import("std");
const storage = @import("storage.zig");
// All c imports MUST be placed here
pub const c = @cImport({
    @cInclude("dlfcn.h");
    @cInclude("signal.h");
    @cInclude("poll.h");
    @cInclude("X11/Xlib.h");
    @cInclude("X11/Xatom.h");
    @cInclude("X11/extensions/Xfixes.h");
    @cDefine("XFIXES", "1");
});

const Display = opaque {};
const OpenDisplayFn = *const fn (?[*:0]const u8) callconv(.C) ?*c.Display;

pub const ClipboardContext = struct {
    display: ?*c.Display,
    window: c.Window,
    xopen: OpenDisplayFn,
    xclose: *const fn (*c.Display) callconv(.C) void,

    pub fn init() !ClipboardContext {
        const lib = c.dlopen("libX11.so.6", c.RTLD_LAZY);
        if (lib == null) return error.LibraryNotFound;
        const open_sym = c.dlsym(lib, "XOpenDisplay");
        const close_sym = c.dlsym(lib, "XCloseDisplay");
        if (open_sym == null or close_sym == null) return error.SymbolNotFound;
        const xopen = @as(OpenDisplayFn, @ptrCast(open_sym));
        const xclose = @as(*const fn (*c.Display) callconv(.C) void, @ptrCast(close_sym));
        const display = xopen(null);
        if (display == null) return error.FailedToOpenDisplay;
        const screen = c.XDefaultScreen(display);
        const window = c.XCreateSimpleWindow(display, c.XRootWindow(display, screen), 0, 0, 1, 1, 0, 0, 0);
        return ClipboardContext{
            .display = display,
            .window = window,
            .xopen = xopen,
            .xclose = xclose,
        };
    }

    pub fn deinit(self: *ClipboardContext) void {
        self.xclose(self.display.?);
    }

    pub fn captureClipboard(self: *ClipboardContext, allocator: *const std.mem.Allocator) ![]const u8 {
        const display = self.display orelse return error.FailedToOpenDisplay;
        const clipboard = c.XInternAtom(display, "CLIPBOARD", 0);
        if (c.XGetSelectionOwner(display, clipboard) == 0) {
            return error.ClipboardReadFailed;
        }
        const utf8 = c.XInternAtom(display, "UTF8_STRING", 0);
        const incr = c.XInternAtom(display, "INCR", 0);
        const property = c.XInternAtom(display, "ZCLIP_PROP", 0);
        _ = c.XDeleteProperty(display, self.window, property);
        _ = c.XConvertSelection(display, clipboard, utf8, property, self.window, c.CurrentTime);
        _ = c.XFlush(display);

        var event: c.XEvent = undefined;
        const fd = c.XConnectionNumber(display);
        const deadline_ns: u64 = 500 * std.time.ns_per_ms;
        const start = try std.time.Instant.now();
        var got_notify = false;
        while (true) {
            if (c.XCheckTypedWindowEvent(display, self.window, c.SelectionNotify, &event) != 0) {
                got_notify = true;
                break;
            }
            const now = try std.time.Instant.now();
            const elapsed = now.since(start);
            if (elapsed >= deadline_ns) break;
            const remaining_ms: c_int = @intCast(@max(@as(u64, 1), (deadline_ns - elapsed) / std.time.ns_per_ms));
            var pfd = c.struct_pollfd{ .fd = fd, .events = 0x001, .revents = 0 };
            const rc = c.poll(&pfd, 1, remaining_ms);
            if (rc > 0 and (pfd.revents & 0x001) != 0) {
                _ = c.XPending(display);
            }
        }
        if (!got_notify or event.xselection.property == 0) {
            return error.ClipboardReadFailed;
        }

        var actual_type: c.Atom = 0;
        var actual_format: c_int = 0;
        var nitems: c_ulong = 0;
        var bytes_after: c_ulong = 0;
        var prop: ?*c.u_char = null;
        const probe_status = c.XGetWindowProperty(
            display,
            self.window,
            property,
            0,
            0,
            0,
            c.AnyPropertyType,
            &actual_type,
            &actual_format,
            &nitems,
            &bytes_after,
            &prop,
        );
        if (prop) |p| {
            _ = c.XFree(p);
            prop = null;
        }
        if (probe_status != c.Success or
            actual_type == 0 or
            actual_type == incr or
            (actual_type != utf8 and actual_type != c.XA_STRING) or
            actual_format != 8 or
            bytes_after > storage.MAX_CLIPBOARD_ENTRY_BYTES)
        {
            _ = c.XDeleteProperty(display, self.window, property);
            _ = c.XFlush(display);
            return error.ClipboardReadFailed;
        }

        const total_bytes: usize = @intCast(bytes_after);
        const long_len: c_long = @intCast((total_bytes + 3) / 4);
        const status = c.XGetWindowProperty(
            display,
            self.window,
            property,
            0,
            long_len,
            1, // delete = True
            actual_type,
            &actual_type,
            &actual_format,
            &nitems,
            &bytes_after,
            &prop,
        );
        if (status != c.Success or prop == null or actual_format != 8) {
            if (prop) |p| _ = c.XFree(p);
            return error.ClipboardReadFailed;
        }
        defer _ = c.XFree(prop);

        const len = @as(usize, @intCast(nitems));
        const slice = @as([*]const u8, @ptrCast(prop.?))[0..len];
        const trimmed = std.mem.trimRight(u8, slice, "\r\n");
        return try allocator.dupe(u8, trimmed);
    }

    pub fn setClipboard(self: *ClipboardContext, text: []const u8) !void {
        const display = self.display orelse return error.FailedToOpenDisplay;
        const screen = c.XDefaultScreen(display);
        const window = c.XCreateSimpleWindow(display, c.XRootWindow(display, screen), 0, 0, 1, 1, 0, 0, 0);
        defer _ = c.XDestroyWindow(display, window);
        const clipboard = c.XInternAtom(display, "CLIPBOARD", 0);
        const utf8 = c.XInternAtom(display, "UTF8_STRING", 0);
        const targets = c.XInternAtom(display, "TARGETS", 0);
        _ = c.XInternAtom(display, "INCR", 0);
        _ = c.XSetSelectionOwner(display, clipboard, window, c.CurrentTime);
        _ = c.XFlush(display);
        if (c.XGetSelectionOwner(display, clipboard) != window) {
            return error.FailedToTakeClipboard;
        }
        // Store your data locally so you can respond to SelectionRequests
        const text_copy = try std.heap.page_allocator.dupe(u8, text);
        defer std.heap.page_allocator.free(text_copy);
        _ = c.XInternAtom(display, "ZCLIP_TEMP_PROP", 0); // prop_name
        var event: c.XEvent = undefined;
        var got_request = false;
        const max_wait_ns = std.time.ns_per_s * 5;
        const post_request_delay_ns = std.time.ns_per_ms * 100;
        var start_time = try std.time.Instant.now();
        while (true) {
            if (c.XPending(display) == 0) {
                const now = try std.time.Instant.now();
                if (!got_request and now.since(start_time) > max_wait_ns) {
                    std.debug.print("Timeout: no SelectionRequest received.\n", .{});
                    break;
                }
                if (got_request and now.since(start_time) > post_request_delay_ns) {
                    std.debug.print("Exiting after serving SelectionRequest.\n", .{});
                    break;
                }
                std.time.sleep(std.time.ns_per_ms * 10);
                continue;
            }
            _ = c.XNextEvent(display, &event);
            if (event.type == c.SelectionRequest) {
                got_request = true;
                start_time = try std.time.Instant.now(); // reset to measure post-request delay
                const sel_req = event.xselectionrequest;
                var response: c.XSelectionEvent = .{
                    .type = c.SelectionNotify,
                    .serial = sel_req.serial,
                    .send_event = 1,
                    .display = sel_req.display,
                    .requestor = sel_req.requestor,
                    .selection = sel_req.selection,
                    .target = sel_req.target,
                    .property = sel_req.property,
                    .time = sel_req.time,
                };
                if (sel_req.target == targets) {
                    const supported: [2]c.Atom = .{ utf8, targets };
                    _ = c.XChangeProperty(
                        display,
                        sel_req.requestor,
                        sel_req.property,
                        c.XA_ATOM,
                        32,
                        c.PropModeReplace,
                        @ptrCast(&supported),
                        supported.len,
                    );
                }
                else if (sel_req.target == utf8) {
                    _ = c.XChangeProperty(
                        display,
                        sel_req.requestor,
                        sel_req.property,
                        utf8,
                        8,
                        c.PropModeReplace,
                        @ptrCast(text_copy.ptr),
                        @intCast(text_copy.len),
                    );
                }
                else {
                    response.property = 0; // unsupported target
                }
                _ = c.XSendEvent(display, sel_req.requestor, 0, 0, @ptrCast(&response));
                _ = c.XFlush(display);
            }
        }
    }
};

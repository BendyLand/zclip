const std = @import("std");
const sqlite = @import("sqlite");

pub const MAX_CLIPBOARD_ENTRY_BYTES: usize = 16 * 1024 * 1024;
pub const LEGACY_DB_PATH: [:0]const u8 = "/tmp/zclip.db";

pub fn isValidClipboardText(text: []const u8) bool {
    if (text.len > MAX_CLIPBOARD_ENTRY_BYTES) return false;
    for (text) |b| {
        // Reject NUL, DEL, and binary C0 control bytes (allow \t, \n, \r, and ESC).
        if (b == 0x7f) return false;
        if (b < 0x20 and b != '\t' and b != '\n' and b != '\r' and b != 0x1b) {
            return false;
        }
    }
    return std.unicode.utf8ValidateSlice(text);
}

fn ensureParentDirExists(file_path: []const u8) !void {
    const dir = std.fs.path.dirname(file_path) orelse return;
    if (dir.len == 0) return;
    if (std.fs.path.isAbsolute(dir)) {
        const rel = std.mem.trimLeft(u8, dir, "/");
        if (rel.len == 0) return;
        var root = try std.fs.openDirAbsolute("/", .{});
        defer root.close();
        try root.makePath(rel);
    }
    else {
        try std.fs.cwd().makePath(dir);
    }
}

fn checkFileExists(file_path: []const u8) !void {
    if (std.fs.path.isAbsolute(file_path)) {
        try std.fs.accessAbsolute(file_path, .{});
    }
    else {
        try std.fs.cwd().access(file_path, .{});
    }
}

pub fn resolveDbPathAlloc(allocator: std.mem.Allocator) ![:0]u8 {
    if (std.posix.getenv("ZCLIP_DB_PATH")) |override| {
        if (override.len > 0) {
            return allocator.dupeZ(u8, override);
        }
    }
    if (std.posix.getenv("XDG_DATA_HOME")) |xdg| {
        if (xdg.len > 0 and std.fs.path.isAbsolute(xdg)) {
            return std.fs.path.joinZ(allocator, &.{ xdg, "zclip", "zclip.db" });
        }
    }
    if (std.posix.getenv("HOME")) |home| {
        if (home.len > 0 and std.fs.path.isAbsolute(home)) {
            return std.fs.path.joinZ(allocator, &.{ home, ".local", "share", "zclip", "zclip.db" });
        }
    }
    return allocator.dupeZ(u8, LEGACY_DB_PATH);
}

pub const Tray = struct {
    items: std.ArrayList([]const u8),

    pub fn init(allocator: std.mem.Allocator) Tray {
        return Tray{
            .items = std.ArrayList([]const u8).init(allocator),
        };
    }

    pub fn deinit(self: *Tray) void {
        self.items.deinit();
    }
};

pub const MasterList = struct {
    items: std.StringHashMap(usize),
    allocator: std.mem.Allocator,
    latest: usize = 0,

    pub const IndexedEntry = struct {
        text: []const u8,
        index: usize,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.index < b.index;
        }
    };

    pub fn init(allocator: std.mem.Allocator) MasterList {
        return MasterList{
            .items = std.StringHashMap(usize).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn add(self: *MasterList, value: []const u8) !void {
        if (self.items.contains(value)) return;
        const copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(copy);
        try self.items.put(copy, self.latest);
        self.latest +|= 1;
    }

    /// Add `value` if new, or promote it to the most recent index (`latest`) if it already exists.
    pub fn push(self: *MasterList, value: []const u8) !void {
        return self.set(value, self.latest);
    }

    pub fn set(self: *MasterList, key: []const u8, value: usize) !void {
        if (self.items.getPtr(key)) |existing_val| {
            existing_val.* = value;
        }
        else {
            const copy = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(copy);
            try self.items.put(copy, value);
        }
        if (value >= self.latest) {
            self.latest = value +| 1;
        }
    }

    pub fn contains(self: *MasterList, value: []const u8) bool {
        return self.items.contains(value);
    }

    /// Free all owned entry strings and reset both `MasterList` and `Tray`
    /// together so `Tray` never holds dangling slices into freed keys.
    pub fn clear(self: *MasterList, tray: *Tray) void {
        tray.items.clearRetainingCapacity();
        var it = self.items.keyIterator();
        while (it.next()) |key| {
            self.allocator.free(key.*);
        }
        self.items.clearRetainingCapacity();
        self.latest = 0;
    }

    pub fn deinit(self: *MasterList) void {
        var it = self.items.keyIterator();
        while (it.next()) |key| {
            self.allocator.free(key.*);
        }
        self.items.deinit();
    }

    pub fn collectSorted(self: *MasterList, allocator: std.mem.Allocator) ![]IndexedEntry {
        const count = self.items.count();
        const temp = try allocator.alloc(IndexedEntry, count);
        var it = self.items.iterator();
        var i: usize = 0;
        while (it.next()) |entry| : (i += 1) {
            temp[i] = .{
                .text = entry.key_ptr.*,
                .index = entry.value_ptr.*,
            };
        }
        std.mem.sort(IndexedEntry, temp, {}, IndexedEntry.lessThan);
        return temp;
    }

    pub fn updateTray(self: *MasterList, tray: *Tray) !void {
        const temp = try self.collectSorted(self.allocator);
        defer self.allocator.free(temp);

        try tray.items.ensureTotalCapacity(temp.len);
        tray.items.items.len = temp.len;
        for (temp, 0..) |entry, idx| {
            tray.items.items[idx] = entry.text;
        }
    }
};

pub const DB = struct {
    db: sqlite.Db,

    pub fn init(allocator: std.mem.Allocator) !DB {
        return initForSave(allocator);
    }

    pub fn initForSave(allocator: std.mem.Allocator) !DB {
        const db_path = try resolveDbPathAlloc(allocator);
        defer allocator.free(db_path);
        try ensureParentDirExists(db_path);
        return initAtPath(db_path);
    }

    pub fn initForLoad(allocator: std.mem.Allocator) !DB {
        const db_path = try resolveDbPathAlloc(allocator);
        defer allocator.free(db_path);
        return initAtPathReadOnly(db_path) catch |err| {
            const has_explicit_override = if (std.posix.getenv("ZCLIP_DB_PATH")) |v| v.len > 0 else false;
            if (!has_explicit_override and !std.mem.eql(u8, db_path, LEGACY_DB_PATH)) {
                return initAtPathReadOnly(LEGACY_DB_PATH);
            }
            return err;
        };
    }

    pub fn initAtPath(path: [:0]const u8) !DB {
        const db = try sqlite.Db.init(.{
            .mode = sqlite.Db.Mode{ .File = path },
            .open_flags = .{
                .write = true,
                .create = true,
            },
            .threading_mode = .MultiThread,
        });
        return DB{ .db = db };
    }

    pub fn initAtPathReadOnly(path: [:0]const u8) !DB {
        try checkFileExists(path);
        const db = try sqlite.Db.init(.{
            .mode = sqlite.Db.Mode{ .File = path },
            .open_flags = .{
                .write = false,
                .create = false,
            },
            .threading_mode = .MultiThread,
        });
        return DB{ .db = db };
    }

    pub fn deinit(self: *DB) void {
        self.db.deinit();
    }

    pub fn saveEntries(self: *DB, entries: *MasterList) !void {
        const sorted = try entries.collectSorted(entries.allocator);
        defer entries.allocator.free(sorted);

        const createQuery =
            \\CREATE TABLE IF NOT EXISTS clipboard (
            \\    id INTEGER NOT NULL,
            \\    text TEXT UNIQUE NOT NULL PRIMARY KEY
            \\);
        ;
        var createStmt = try self.db.prepare(createQuery);
        defer createStmt.deinit();
        createStmt.exec(.{}, .{}) catch |err| {
            std.debug.print("Unable to create sqlite db for clipboard entries: {any}\n", .{err});
            return error.TableNotCreated;
        };

        var beginStmt = try self.db.prepare("BEGIN IMMEDIATE");
        defer beginStmt.deinit();
        try beginStmt.exec(.{}, .{});
        errdefer {
            if (self.db.prepare("ROLLBACK")) |rb_val| {
                var rollbackStmt = rb_val;
                defer rollbackStmt.deinit();
                rollbackStmt.exec(.{}, .{}) catch {};
            }
            else |_| {}
        }

        const clearQuery = "DELETE FROM clipboard";
        var clearStmt = try self.db.prepare(clearQuery);
        defer clearStmt.deinit();
        try clearStmt.exec(.{}, .{});

        const insertQuery = "INSERT INTO clipboard (id, text) VALUES (?, ?)";
        var insertStmt = try self.db.prepare(insertQuery);
        defer insertStmt.deinit();
        var next_id: i64 = 0;
        for (sorted) |entry| {
            if (entry.text.len == 0 or !isValidClipboardText(entry.text)) continue;
            insertStmt.reset();
            try insertStmt.exec(.{}, .{
                .id = next_id,
                .text = entry.text,
            });
            next_id += 1;
        }

        var commitStmt = try self.db.prepare("COMMIT");
        defer commitStmt.deinit();
        try commitStmt.exec(.{}, .{});
    }

    pub fn loadEntries(
        self: *DB,
        master: *MasterList,
        tray: *Tray,
        allocator: std.mem.Allocator,
    ) !void {
        const Entry = struct {
            id: i64,
            text: []const u8,
        };
        const query = "SELECT id, text FROM clipboard ORDER BY id ASC, rowid ASC;";
        var stmt = try self.db.prepare(query);
        defer stmt.deinit();
        const entries = try stmt.all(Entry, allocator, .{}, .{});
        defer {
            for (entries) |entry| {
                allocator.free(entry.text);
            }
            allocator.free(entries);
        }

        var next_master = MasterList.init(master.allocator);
        errdefer next_master.deinit();

        var next_tray = Tray.init(tray.items.allocator);
        errdefer next_tray.deinit();

        for (entries) |entry| {
            const trimmed = std.mem.trimRight(u8, entry.text, "\r\n");
            if (trimmed.len == 0 or !isValidClipboardText(trimmed)) continue;
            try next_master.add(trimmed);
        }
        try next_master.updateTray(&next_tray);

        master.deinit();
        master.* = next_master;
        tray.deinit();
        tray.* = next_tray;
    }
};

test "MasterList and Tray keep slices valid across add, clear, and >u16 indices" {
    const allocator = std.testing.allocator;
    var master = MasterList.init(allocator);
    defer master.deinit();
    var tray = Tray.init(allocator);
    defer tray.deinit();

    master.latest = std.math.maxInt(u16);
    try master.add("entry-65535");
    try master.add("entry-65536");
    try master.add("entry-65537");
    try master.updateTray(&tray);

    try std.testing.expectEqual(@as(usize, 3), tray.items.items.len);
    try std.testing.expectEqualStrings("entry-65535", tray.items.items[0]);
    try std.testing.expectEqualStrings("entry-65536", tray.items.items[1]);
    try std.testing.expectEqualStrings("entry-65537", tray.items.items[2]);

    master.clear(&tray);
    try std.testing.expectEqual(@as(usize, 0), tray.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), master.items.count());
    try std.testing.expectEqual(@as(usize, 0), master.latest);
}

test "DB save and load preserves ordering, updates latest, and leaks nothing" {
    const allocator = std.testing.allocator;
    const db_path = "/tmp/zclip_test_roundtrip.db";
    std.fs.cwd().deleteFile(db_path) catch {};
    defer std.fs.cwd().deleteFile(db_path) catch {};

    {
        var master = MasterList.init(allocator);
        defer master.deinit();
        try master.add("first");
        try master.add("second");
        try master.add("third");

        var db = try DB.initAtPath(db_path);
        defer db.deinit();
        try db.saveEntries(&master);
    }

    {
        var master = MasterList.init(allocator);
        defer master.deinit();
        var tray = Tray.init(allocator);
        defer tray.deinit();
        try master.add("stale-entry");
        try master.updateTray(&tray);

        var db = try DB.initAtPath(db_path);
        defer db.deinit();
        try db.loadEntries(&master, &tray, allocator);

        // Tray and latest must reflect loaded entries so subsequent adds sort at the end.
        try std.testing.expectEqual(@as(usize, 3), tray.items.items.len);
        try std.testing.expectEqualStrings("first", tray.items.items[0]);
        try std.testing.expectEqualStrings("second", tray.items.items[1]);
        try std.testing.expectEqualStrings("third", tray.items.items[2]);

        try master.add("fourth");
        try master.updateTray(&tray);
        try std.testing.expectEqual(@as(usize, 4), tray.items.items.len);
        try std.testing.expectEqualStrings("fourth", tray.items.items[3]);
    }
}

test "DB load filters corrupted rows, normalizes duplicate IDs, and keeps state intact on missing table" {
    const allocator = std.testing.allocator;
    const db_path = "/tmp/zclip_test_corrupt_load.db";
    std.fs.cwd().deleteFile(db_path) catch {};
    defer std.fs.cwd().deleteFile(db_path) catch {};

    {
        var db = try DB.initAtPath(db_path);
        defer db.deinit();

        // Missing table must not wipe existing in-memory entries.
        var keep_master = MasterList.init(allocator);
        defer keep_master.deinit();
        var keep_tray = Tray.init(allocator);
        defer keep_tray.deinit();
        try keep_master.add("keep-me");
        try keep_master.updateTray(&keep_tray);
        try std.testing.expectError(error.SQLiteError, db.loadEntries(&keep_master, &keep_tray, allocator));
        try std.testing.expectEqual(@as(usize, 1), keep_tray.items.items.len);
        try std.testing.expectEqualStrings("keep-me", keep_tray.items.items[0]);

        try db.db.exec("CREATE TABLE clipboard (id INTEGER NOT NULL, text TEXT UNIQUE NOT NULL PRIMARY KEY);", .{}, .{});
        try db.db.exec("INSERT INTO clipboard (id, text) VALUES (-5, 'neg-first')", .{}, .{});
        try db.db.exec("INSERT INTO clipboard (id, text) VALUES (-1, '')", .{}, .{});
        try db.db.exec("INSERT INTO clipboard (id, text) VALUES (0, 'dup-a')", .{}, .{});
        try db.db.exec("INSERT INTO clipboard (id, text) VALUES (0, 'bad\x01ctrl')", .{}, .{});
        try db.db.exec("INSERT INTO clipboard (id, text) VALUES (0, 'dup-b\r\n')", .{}, .{});
    }

    {
        var master = MasterList.init(allocator);
        defer master.deinit();
        var tray = Tray.init(allocator);
        defer tray.deinit();

        var db = try DB.initAtPathReadOnly(db_path);
        defer db.deinit();
        try db.loadEntries(&master, &tray, allocator);

        try std.testing.expectEqual(@as(usize, 3), tray.items.items.len);
        try std.testing.expectEqualStrings("neg-first", tray.items.items[0]);
        try std.testing.expectEqualStrings("dup-a", tray.items.items[1]);
        try std.testing.expectEqualStrings("dup-b", tray.items.items[2]);
        try std.testing.expectEqual(@as(usize, 3), master.latest);
    }
}

test "MasterList.push promotes existing entry to end of tray without duplicating" {
    const allocator = std.testing.allocator;
    var master = MasterList.init(allocator);
    defer master.deinit();
    var tray = Tray.init(allocator);
    defer tray.deinit();

    try master.push("test");
    try master.updateTray(&tray);
    try std.testing.expectEqual(@as(usize, 1), tray.items.items.len);
    try std.testing.expectEqualStrings("test", tray.items.items[0]);

    try master.push("test2");
    try master.updateTray(&tray);
    try std.testing.expectEqual(@as(usize, 2), tray.items.items.len);
    try std.testing.expectEqualStrings("test", tray.items.items[0]);
    try std.testing.expectEqualStrings("test2", tray.items.items[1]);

    // Re-pushing "test" must promote it to the latest position in tray.
    try master.push("test");
    try master.updateTray(&tray);
    try std.testing.expectEqual(@as(usize, 2), tray.items.items.len);
    try std.testing.expectEqualStrings("test2", tray.items.items[0]);
    try std.testing.expectEqualStrings("test", tray.items.items[1]);
}

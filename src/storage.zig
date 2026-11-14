const std = @import("std");
const sqlite = @import("sqlite");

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

    pub fn updateTray(self: *MasterList, tray: *Tray) !void {
        const IndexedEntry = struct {
            text: []const u8,
            index: usize,

            fn lessThan(_: void, a: @This(), b: @This()) bool {
                return a.index < b.index;
            }
        };

        const count = self.items.count();
        const temp = try self.allocator.alloc(IndexedEntry, count);
        defer self.allocator.free(temp);

        var it = self.items.iterator();
        var i: usize = 0;
        while (it.next()) |entry| : (i += 1) {
            temp[i] = .{
                .text = entry.key_ptr.*,
                .index = entry.value_ptr.*,
            };
        }

        std.mem.sort(IndexedEntry, temp, {}, IndexedEntry.lessThan);

        try tray.items.ensureTotalCapacity(count);
        tray.items.items.len = count;
        for (temp, 0..) |entry, idx| {
            tray.items.items[idx] = entry.text;
        }
    }
};

pub const DB = struct {
    db: sqlite.Db,

    pub fn init() !DB {
        return initAtPath("/tmp/zclip.db");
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

    pub fn deinit(self: *DB) void {
        self.db.deinit();
    }

    pub fn saveEntries(self: *DB, entries: *MasterList) !void {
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
        var it = entries.items.iterator();
        while (it.next()) |entry| {
            insertStmt.reset();
            try insertStmt.exec(.{}, .{
                .id = @as(i64, @intCast(entry.value_ptr.*)),
                .text = entry.key_ptr.*,
            });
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
        const query = "SELECT id, text FROM clipboard ORDER BY id ASC;";
        var stmt = try self.db.prepare(query);
        defer stmt.deinit();
        const entries = try stmt.all(Entry, allocator, .{}, .{});
        defer {
            for (entries) |entry| {
                allocator.free(entry.text);
            }
            allocator.free(entries);
        }

        master.clear(tray);
        for (entries) |entry| {
            const idx: usize = if (entry.id < 0) 0
             else @intCast(entry.id);
            try master.set(entry.text, idx);
        }
        try master.updateTray(tray);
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

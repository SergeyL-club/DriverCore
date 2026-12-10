const std = @import("std");
const sdk = @import("sdk");
const mod = @import("root.zig");

const assert = std.debug.assert;
const Alignment = std.mem.Alignment;
const Allocator = std.mem.Allocator;

const ComponentID = sdk.ComponentID;
const Layout = sdk.Layout;

const ComponentRegistry = mod.ComponentRegistry;

/// Хранилище глобальных ресурсов (`1` на `ComponentID`).
pub const ResourceStore = struct {
    pub const Self = @This();

    /// Ошибки добавления или обновления ресурса.
    pub const ErrorInsert = Allocator.Error || error{
        UnknownResource,
        NullResourceData,
    };

    /// Ошибки удаления ресурса.
    pub const ErrorRemove = error{ResourceNotFound};

    /// Общий набор ошибок `ResourceStore`.
    pub const Error = ErrorInsert || ErrorRemove;

    /// Выделенный блок ресурса и его `Layout`.
    pub const Entry = struct {
        /// Указатель на выровненную память ресурса.
        ptr: [*]u8,
        /// Раскладка типа ресурса.
        layout: Layout,
    };

    entries: std.AutoHashMapUnmanaged(u64, Entry),

    /// Пустое хранилище ресурсов.
    pub const empty: Self = .{ .entries = .empty };

    /// Освобождает все ресурсы и таблицу записей.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| freeEntry(gpa, entry.*);
        self.entries.deinit(gpa);
        self.* = .empty;
    }

    /// Добавляет или обновляет ресурс на месте.
    pub fn insertRaw(self: *Self, gpa: Allocator, registry: *const ComponentRegistry, comp_id: ComponentID, raw_data: ?[*]const u8) ErrorInsert!void {
        const layout = registry.getLayout(comp_id) orelse return error.UnknownResource;
        if (layout.size > 0 and raw_data == null) return error.NullResourceData;

        if (self.entries.get(comp_id.id)) |existing| {
            assert(existing.layout.eql(layout));
            if (layout.size > 0) @memcpy(existing.ptr[0..layout.size], raw_data.?[0..layout.size]);
            return;
        }

        const align_bytes = @max(layout.alignment, 1);
        const align_obj = Alignment.fromByteUnits(align_bytes);
        const raw_ptr: [*]u8 = if (layout.size == 0)
            @ptrFromInt(std.mem.alignBackward(usize, std.math.maxInt(usize), align_bytes))
        else blk: {
            const mem = gpa.rawAlloc(layout.size, align_obj, @returnAddress()) orelse return error.OutOfMemory;
            @memcpy(mem[0..layout.size], raw_data.?[0..layout.size]);
            break :blk mem;
        };

        errdefer if (layout.size > 0) {
            gpa.rawFree(raw_ptr[0..layout.size], align_obj, @returnAddress());
        };

        try self.entries.put(gpa, comp_id.id, .{ .ptr = raw_ptr, .layout = layout });
    }

    /// Типизированно вставляет или обновляет ресурс.
    pub fn insert(self: *Self, gpa: Allocator, registry: *const ComponentRegistry, comp_id: ComponentID, value: anytype) ErrorInsert!void {
        const Value = @TypeOf(value);
        assert(Layout.from(Value).eql(registry.getLayout(comp_id).?));
        const raw: ?[*]const u8 = if (@sizeOf(Value) == 0) null else @ptrCast(&value);
        try self.insertRaw(gpa, registry, comp_id, raw);
    }

    /// Возвращает сырой указатель на ресурс или `null`.
    pub inline fn getRaw(self: *const Self, comp_id: ComponentID) ?[*]u8 {
        const entry = self.entries.get(comp_id.id) orelse return null;
        return entry.ptr;
    }

    /// Возвращает типизированный указатель на ресурс.
    pub inline fn getPtr(self: *const Self, comptime Target: type, comp_id: ComponentID) ?*Target {
        const entry = self.entries.get(comp_id.id) orelse return null;
        assert(Layout.from(Target).eql(entry.layout));
        return @ptrCast(@alignCast(entry.ptr));
    }

    /// Проверяет наличие ресурса `comp_id`.
    pub inline fn contains(self: *const Self, comp_id: ComponentID) bool {
        return self.entries.contains(comp_id.id);
    }

    /// Удаляет ресурс и освобождает его память.
    pub fn remove(self: *Self, gpa: Allocator, comp_id: ComponentID) ErrorRemove!void {
        const kv = self.entries.fetchRemove(comp_id.id) orelse return error.ResourceNotFound;
        freeEntry(gpa, kv.value);
    }

    fn freeEntry(gpa: Allocator, entry: Entry) void {
        if (entry.layout.size == 0) return;
        const align_obj = Alignment.fromByteUnits(@max(entry.layout.alignment, 1));
        gpa.rawFree(entry.ptr[0..entry.layout.size], align_obj, @returnAddress());
    }
};

test "ResourceStore: insert, stable pointer, ZST, null guard, and remove" {
    const TimeRes = extern struct { delta: f32, total: f64 };
    const MarkerRes = struct {};

    const gpa = std.testing.allocator;
    var reg: ComponentRegistry = .init(3);
    defer reg.deinit(gpa);

    const time_id = try reg.register(gpa, TimeRes);
    const marker_id = try reg.register(gpa, MarkerRes);

    var resources: ResourceStore = .empty;
    defer resources.deinit(gpa);

    try std.testing.expectError(
        error.NullResourceData,
        resources.insertRaw(gpa, &reg, time_id, null),
    );

    try resources.insert(gpa, &reg, time_id, TimeRes{ .delta = 0.016, .total = 1.0 });
    const stable_ptr = resources.getPtr(TimeRes, time_id).?;
    try std.testing.expectEqual(@as(f32, 0.016), stable_ptr.delta);

    // Повторная вставка обновляет данные на месте без смены адреса
    try resources.insert(gpa, &reg, time_id, TimeRes{ .delta = 0.033, .total = 2.0 });
    try std.testing.expectEqual(stable_ptr, resources.getPtr(TimeRes, time_id).?);
    try std.testing.expectEqual(@as(f64, 2.0), stable_ptr.total);

    try resources.insert(gpa, &reg, marker_id, MarkerRes{});
    try std.testing.expect(resources.contains(marker_id));

    try resources.remove(gpa, time_id);
    try std.testing.expect(!resources.contains(time_id));
}

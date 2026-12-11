const std = @import("std");
const mod = @import("root.zig");

const assert = std.debug.assert;

const Layout = mod.Layout;
const ResourceHandle = mod.ResourceHandle;
const ResourceID = mod.ResourceID;

/// C-ABI интерфейс доступа к глобальным ресурсам мира (`1` на тип).
pub const ResourcesApi = extern struct {
    pub const Self = @This();

    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = extern struct {
        register: *const fn (
            ctx: ?*anyopaque,
            name_ptr: [*]const u8,
            name_len: usize,
            layout: Layout,
        ) callconv(.c) ResourceID,
        find: *const fn (
            ctx: ?*anyopaque,
            name_ptr: [*]const u8,
            name_len: usize,
        ) callconv(.c) ResourceID,
        insert: *const fn (
            ctx: ?*anyopaque,
            id: ResourceID,
            data_ptr: ?[*]const u8,
            data_len: usize,
        ) callconv(.c) bool,
        get: *const fn (ctx: ?*anyopaque, id: ResourceID) callconv(.c) ?[*]u8,
        contains: *const fn (ctx: ?*anyopaque, id: ResourceID) callconv(.c) bool,
        remove: *const fn (ctx: ?*anyopaque, id: ResourceID) callconv(.c) bool,
    };

    /// Идемпотентно регистрирует тип `Target` и возвращает его хэндл.
    pub fn register(self: Self, comptime Target: type) ResourceHandle(Target) {
        return self.registerNamed(@typeName(Target), Target);
    }

    /// Идемпотентно регистрирует тип `Target` под явным именем `name`.
    pub fn registerNamed(self: Self, name: []const u8, comptime Target: type) ResourceHandle(Target) {
        const raw = self.vtable.register(self.ctx, name.ptr, name.len, .from(Target));
        return .fromRaw(raw);
    }

    /// Ищет ранее зарегистрированный ресурс `Target` по `@typeName(Target)`.
    pub fn find(self: Self, comptime Target: type) ResourceHandle(Target) {
        return self.findNamed(@typeName(Target), Target);
    }

    /// Ищет ранее зарегистрированный ресурс `Target` по имени `name`.
    pub fn findNamed(self: Self, name: []const u8, comptime Target: type) ResourceHandle(Target) {
        const raw = self.vtable.find(self.ctx, name.ptr, name.len);
        return .fromRaw(raw);
    }

    /// Копирует `value` в глобальный ресурс по хэндлу `handle`.
    pub fn insert(self: Self, comptime Target: type, handle: ResourceHandle(Target), value: Target) bool {
        assert(handle.isValid());
        const bytes: ?[*]const u8 = if (@sizeOf(Target) == 0) null else @ptrCast(&value);
        return self.vtable.insert(self.ctx, handle.raw, bytes, @sizeOf(Target));
    }

    /// Регистрирует тип `Target` при необходимости и записывает `value`.
    pub fn insertType(self: Self, comptime Target: type, value: Target) bool {
        const handle = self.register(Target);
        if (!handle.isValid()) return false;
        return self.insert(Target, handle, value);
    }

    /// Возвращает мутабельный указатель на ресурс по хэндлу или `null`.
    pub fn get(self: Self, comptime Target: type, handle: ResourceHandle(Target)) ?*Target {
        if (!handle.isValid()) return null;
        const raw = self.vtable.get(self.ctx, handle.raw) orelse return null;
        return @ptrCast(@alignCast(raw));
    }

    /// Возвращает константный указатель на ресурс по хэндлу или `null`.
    pub fn getConst(self: Self, comptime Target: type, handle: ResourceHandle(Target)) ?*const Target {
        if (!handle.isValid()) return null;
        const raw = self.vtable.get(self.ctx, handle.raw) orelse return null;
        return @ptrCast(@alignCast(raw));
    }

    /// Находит ресурс `Target` по имени типа и возвращает мутабельный указатель.
    pub fn getType(self: Self, comptime Target: type) ?*Target {
        return self.get(Target, self.find(Target));
    }

    /// Находит ресурс `Target` по имени типа и возвращает константный указатель.
    pub fn getConstType(self: Self, comptime Target: type) ?*const Target {
        return self.getConst(Target, self.find(Target));
    }

    /// Проверяет, установлен ли ресурс для хэндла `handle`.
    pub fn contains(self: Self, comptime Target: type, handle: ResourceHandle(Target)) bool {
        if (!handle.isValid()) return false;
        return self.vtable.contains(self.ctx, handle.raw);
    }

    /// Проверяет, установлен ли ресурс для типа `Target`.
    pub fn containsType(self: Self, comptime Target: type) bool {
        return self.contains(Target, self.find(Target));
    }

    /// Ставит удаление ресурса `handle` в очередь на ближайшем барьере кадра.
    pub fn remove(self: Self, comptime Target: type, handle: ResourceHandle(Target)) bool {
        if (!handle.isValid()) return false;
        return self.vtable.remove(self.ctx, handle.raw);
    }

    /// Ставит удаление ресурса `Target` в очередь на ближайшем барьере кадра.
    pub fn removeType(self: Self, comptime Target: type) bool {
        return self.remove(Target, self.find(Target));
    }
};

test "ResourcesApi: register, insert, get, contains, and remove via mock vtable" {
    const RenderConfig = extern struct { vsync: bool, max_fps: u32 };

    const MockStore = struct {
        id_counter: u64 = 0,
        last_name: []const u8 = "",
        stored: RenderConfig = .{ .vsync = false, .max_fps = 0 },
        has_value: bool = false,
        remove_queued: bool = false,

        const vt: ResourcesApi.VTable = .{
            .register = onRegister,
            .find = onFind,
            .insert = onInsert,
            .get = onGet,
            .contains = onContains,
            .remove = onRemove,
        };

        fn onRegister(raw: ?*anyopaque, name_ptr: [*]const u8, name_len: usize, _: Layout) callconv(.c) ResourceID {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.last_name = name_ptr[0..name_len];
            self.id_counter += 1;
            return .fromU64(self.id_counter);
        }

        fn onFind(raw: ?*anyopaque, name_ptr: [*]const u8, name_len: usize) callconv(.c) ResourceID {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, self.last_name, name_ptr[0..name_len])) {
                return .fromU64(self.id_counter);
            }
            return .empty;
        }

        fn onInsert(raw: ?*anyopaque, id: ResourceID, data_ptr: ?[*]const u8, data_len: usize) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!id.isValid() or data_len != @sizeOf(RenderConfig)) return false;
            const src: *const RenderConfig = @ptrCast(@alignCast(data_ptr.?));
            self.stored = src.*;
            self.has_value = true;
            return true;
        }

        fn onGet(raw: ?*anyopaque, id: ResourceID) callconv(.c) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!id.isValid() or !self.has_value) return null;
            return @ptrCast(&self.stored);
        }

        fn onContains(raw: ?*anyopaque, id: ResourceID) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return id.isValid() and self.has_value;
        }

        fn onRemove(raw: ?*anyopaque, id: ResourceID) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!id.isValid()) return false;
            self.remove_queued = true;
            return true;
        }
    };

    var mock: MockStore = .{};
    const api: ResourcesApi = .{ .ctx = &mock, .vtable = &MockStore.vt };

    const handle = api.register(RenderConfig);
    try std.testing.expect(handle.isValid());
    try std.testing.expect(!api.contains(RenderConfig, handle));

    try std.testing.expect(api.insert(RenderConfig, handle, .{ .vsync = true, .max_fps = 144 }));
    try std.testing.expect(api.containsType(RenderConfig));

    const cfg = api.getType(RenderConfig).?;
    try std.testing.expectEqual(@as(u32, 144), cfg.max_fps);
    try std.testing.expect(api.getConst(RenderConfig, handle).?.vsync);

    try std.testing.expect(api.removeType(RenderConfig));
    try std.testing.expect(mock.remove_queued);
}

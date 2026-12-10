const std = @import("std");
const sdk = @import("sdk");
const entity_store = @import("entity_store");

const Allocator = std.mem.Allocator;

const World = entity_store.World;

/// Вид отложенной операции над пакетом.
pub const RequestKind = enum(u8) {
    load = 0,
    unload = 1,
    reload = 2,
};

/// Один заказ от пакета (`game`) к ядру.
pub const PackageRequest = struct {
    kind: RequestKind,
    text: []u8,
};

/// Очередь заказов на загрузку/выгрузку пакетов (ресурс `1` на мир).
pub const PackageRequests = struct {
    pub const Self = @This();

    gpa: Allocator,
    items: std.ArrayListUnmanaged(PackageRequest),

    /// Создаёт пустую очередь, привязанную к `gpa`.
    pub fn init(gpa: Allocator) Self {
        return .{
            .gpa = gpa,
            .items = .empty,
        };
    }

    /// Освобождает все необработанные заказы и буфер.
    pub fn deinit(self: *Self) void {
        for (self.items.items) |req| self.gpa.free(req.text);
        self.items.deinit(self.gpa);
        self.items = .empty;
    }

    /// Добавляет заказ с дедупом по `(kind, text)`.
    pub fn push(self: *Self, kind: RequestKind, text: []const u8) Allocator.Error!void {
        if (text.len == 0) return;
        for (self.items.items) |existing| {
            if (existing.kind == kind and std.mem.eql(u8, existing.text, text)) return;
        }
        const owned = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(owned);
        try self.items.append(self.gpa, .{ .kind = kind, .text = owned });
    }

    /// Забирает все заказы; вызывающий освобождает срез и `text`.
    pub fn takeAll(self: *Self) Allocator.Error![]PackageRequest {
        return self.items.toOwnedSlice(self.gpa);
    }

    /// Возвращает `sdk.PackagesApi` поверх `self`.
    pub fn asApi(self: *Self) sdk.PackagesApi {
        return .{
            .ctx = self,
            .vtable = &api_vtable,
        };
    }

    const api_vtable: sdk.PackagesApi.VTable = .{
        .requestLoad = onRequestLoad,
        .requestUnload = onRequestUnload,
        .requestReload = onRequestReload,
    };

    fn onRequestReload(raw: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) bool {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        self.push(.reload, ptr[0..len]) catch return false;
        return true;
    }

    fn onRequestLoad(raw: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) bool {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        self.push(.load, ptr[0..len]) catch return false;
        return true;
    }

    fn onRequestUnload(raw: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) bool {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        self.push(.unload, ptr[0..len]) catch return false;
        return true;
    }
};

/// Освобождает массив заказов, полученный из `takeAll`.
pub fn freeRequests(gpa: Allocator, list: []PackageRequest) void {
    for (list) |req| gpa.free(req.text);
    if (list.len != 0) gpa.free(list);
}

/// Регистрирует ресурс `PackageRequests` в `world` и возвращает указатель.
pub fn ensureRequests(world: *World, gpa: Allocator) !*PackageRequests {
    const res_id = try world.register(gpa, PackageRequests);
    if (world.getResource(PackageRequests, res_id) == null) {
        try world.insertResource(gpa, res_id, PackageRequests.init(gpa));
    }
    return world.getResource(PackageRequests, res_id).?;
}

/// Освобождает ресурс `PackageRequests` в `world`.
pub fn deinitRequests(world: *World) void {
    const res_id = world.registry.getIdByName(@typeName(PackageRequests)) orelse return;
    if (world.getResource(PackageRequests, res_id)) |reqs| {
        reqs.deinit();
    }
}

test "PackageRequests: deduplicates load/unload calls via PackagesApi" {
    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer {
        deinitRequests(&world);
        world.deinit(gpa);
    }

    const reqs = try ensureRequests(&world, gpa);
    const api = reqs.asApi();

    try std.testing.expect(api.load("zig-out/bin/physics.dll"));
    try std.testing.expect(api.load("zig-out/bin/physics.dll"));
    try std.testing.expect(api.unload("physics"));

    const taken = try reqs.takeAll();
    defer freeRequests(gpa, taken);

    try std.testing.expectEqual(@as(usize, 2), taken.len);
    try std.testing.expectEqual(RequestKind.load, taken[0].kind);
    try std.testing.expectEqualStrings("zig-out/bin/physics.dll", taken[0].text);
    try std.testing.expectEqual(RequestKind.unload, taken[1].kind);
    try std.testing.expectEqualStrings("physics", taken[1].text);
}

const std = @import("std");
const sdk = @import("sdk");
const mod = @import("root.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const Layout = sdk.Layout;
const ResourceID = sdk.ResourceID;
const ResourcesApi = sdk.ResourcesApi;

const World = mod.World;
const WorldCommands = mod.WorldCommands;

/// C-ABI мост между `World.resources`, `WorldCommands` и `sdk.ResourcesApi`.
pub const WorldResources = struct {
    pub const Self = @This();

    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex,
    world: *World,
    commands: *WorldCommands,

    /// Создаёт мост ресурсов поверх `world` и буфера отложенных команд `commands`.
    pub fn init(gpa: Allocator, io: Io, world: *World, commands: *WorldCommands) Self {
        return .{
            .gpa = gpa,
            .io = io,
            .mutex = .init,
            .world = world,
            .commands = commands,
        };
    }

    /// Возвращает `sdk.ResourcesApi` поверх `self`.
    pub fn asApi(self: *Self) ResourcesApi {
        return .{
            .ctx = self,
            .vtable = &API_VTABLE,
        };
    }

    const API_VTABLE: ResourcesApi.VTable = .{
        .register = onRegister,
        .find = onFind,
        .insert = onInsert,
        .get = onGet,
        .contains = onContains,
        .remove = onRemove,
    };

    fn onRegister(raw: ?*anyopaque, name_ptr: [*]const u8, name_len: usize, layout: Layout) callconv(.c) ResourceID {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const cid = self.world.registerRaw(self.gpa, name_ptr[0..name_len], layout) catch return .empty;
        return .fromComponent(cid);
    }

    fn onFind(raw: ?*anyopaque, name_ptr: [*]const u8, name_len: usize) callconv(.c) ResourceID {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const cid = self.world.registry.getIdByName(name_ptr[0..name_len]) orelse return .empty;
        return .fromComponent(cid);
    }

    fn onInsert(raw: ?*anyopaque, id: ResourceID, data_ptr: ?[*]const u8, data_len: usize) callconv(.c) bool {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        if (!id.isValid()) return false;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const cid = id.toComponent();
        const layout = self.world.registry.getLayout(cid) orelse return false;
        if (layout.size != data_len) return false;

        self.world.insertResourceRaw(self.gpa, cid, data_ptr) catch return false;
        return true;
    }

    fn onGet(raw: ?*anyopaque, id: ResourceID) callconv(.c) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        if (!id.isValid()) return null;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        return self.world.getResourceRaw(id.toComponent());
    }

    fn onContains(raw: ?*anyopaque, id: ResourceID) callconv(.c) bool {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        if (!id.isValid()) return false;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        return self.world.resources.contains(id.toComponent());
    }

    fn onRemove(raw: ?*anyopaque, id: ResourceID) callconv(.c) bool {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        return self.commands.queueRemoveResource(id);
    }
};

test "WorldResources: register, insert, stable ptr, and deferred remove on flush" {
    const RenderSettings = extern struct {
        width: u32,
        height: u32,
        vsync: bool,
    };
    const FrameMarker = struct {};

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    var cmds: WorldCommands = .init(gpa, io);
    defer cmds.deinit();

    var world_res: WorldResources = .init(gpa, io, &world, &cmds);
    const api = world_res.asApi();

    const handle = api.register(RenderSettings);
    try std.testing.expect(handle.isValid());
    try std.testing.expect(api.find(RenderSettings).eql(handle));
    try std.testing.expect(!api.contains(RenderSettings, handle));

    try std.testing.expect(api.insert(RenderSettings, handle, .{
        .width = 1920,
        .height = 1080,
        .vsync = true,
    }));
    try std.testing.expect(api.containsType(RenderSettings));

    const ptr_first = api.get(RenderSettings, handle).?;
    try std.testing.expectEqual(@as(u32, 1920), ptr_first.width);

    // Повторная вставка обновляет данные на месте без смены адреса
    try std.testing.expect(api.insertType(RenderSettings, .{
        .width = 2560,
        .height = 1440,
        .vsync = false,
    }));
    const ptr_second = api.getConstType(RenderSettings).?;
    try std.testing.expectEqual(@intFromPtr(ptr_first), @intFromPtr(ptr_second));
    try std.testing.expectEqual(@as(u32, 2560), ptr_second.width);

    // Проверка ZST-ресурса
    try std.testing.expect(api.insertType(FrameMarker, .{}));
    try std.testing.expect(api.containsType(FrameMarker));

    // Удаление откладывается до flush на барьере
    try std.testing.expect(api.remove(RenderSettings, handle));
    try std.testing.expect(api.contains(RenderSettings, handle));

    _ = try cmds.flush(&world);
    try std.testing.expect(!api.contains(RenderSettings, handle));
}

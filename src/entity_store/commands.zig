const std = @import("std");
const sdk = @import("sdk");
const mod = @import("root.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const CommandsApi = sdk.CommandsApi;
const ComponentID = sdk.ComponentID;
const EntityID = sdk.EntityID;
const Layout = sdk.Layout;
const ResourceID = sdk.ResourceID;

const World = mod.World;

const CommandKind = enum(u8) {
    spawn = 0,
    destroy = 1,
    add_last = 2,
    add = 3,
    remove = 4,
    remove_resource = 5,
};

const Command = struct {
    kind: CommandKind,
    entity: EntityID,
    resource_id: ResourceID,
    name: []u8,
    layout: Layout,
    data: []u8,
};

/// Буфер отложенных мутаций `World`, применяемых на барьере.
pub const WorldCommands = struct {
    pub const Self = @This();

    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex,
    items: std.ArrayListUnmanaged(Command),

    /// Создаёт пустой командный буфер.
    pub fn init(gpa: Allocator, io: Io) Self {
        return .{
            .gpa = gpa,
            .io = io,
            .mutex = .init,
            .items = .empty,
        };
    }

    /// Освобождает все неприменённые команды.
    pub fn deinit(self: *Self) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.items.items) |cmd| freeCommand(self.gpa, cmd);
        self.items.deinit(self.gpa);
        self.items = .empty;
    }

    /// Возвращает `sdk.CommandsApi` поверх `self`.
    pub fn asApi(self: *Self) CommandsApi {
        return .{
            .ctx = self,
            .vtable = &API_VTABLE,
        };
    }

    /// Ставит удаление глобального ресурса `res_id` в очередь на барьер.
    pub fn queueRemoveResource(self: *Self, res_id: ResourceID) bool {
        if (!res_id.isValid()) return false;
        return self.pushLocked(.{
            .kind = .remove_resource,
            .entity = .empty,
            .resource_id = res_id,
            .name = &.{},
            .layout = .from(u0),
            .data = &.{},
        });
    }

    /// Применяет накопленные команды; `true`, если буфер был не пуст.
    pub fn flush(self: *Self, world: *World) !bool {
        self.mutex.lockUncancelable(self.io);
        const batch = self.items.toOwnedSlice(self.gpa) catch |err| {
            self.mutex.unlock(self.io);
            return err;
        };
        self.mutex.unlock(self.io);

        if (batch.len == 0) return false;

        defer {
            for (batch) |cmd| freeCommand(self.gpa, cmd);
            self.gpa.free(batch);
        }

        var last_spawned: ?EntityID = null;
        for (batch) |cmd| {
            try applyCommand(world, self.gpa, cmd, &last_spawned);
        }
        return true;
    }

    const API_VTABLE: CommandsApi.VTable = .{
        .spawn = onSpawn,
        .destroy = onDestroy,
        .addLast = onAddLast,
        .add = onAdd,
        .remove = onRemove,
    };

    fn pushLocked(self: *Self, cmd: Command) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        self.items.append(self.gpa, cmd) catch {
            freeCommand(self.gpa, cmd);
            return false;
        };
        return true;
    }

    fn onSpawn(raw: ?*anyopaque) callconv(.c) bool {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        return self.pushLocked(.{
            .kind = .spawn,
            .entity = .empty,
            .resource_id = .empty,
            .name = &.{},
            .layout = .from(u0),
            .data = &.{},
        });
    }

    fn onDestroy(raw: ?*anyopaque, entity: EntityID) callconv(.c) bool {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        return self.pushLocked(.{
            .kind = .destroy,
            .entity = entity,
            .resource_id = .empty,
            .name = &.{},
            .layout = .from(u0),
            .data = &.{},
        });
    }

    fn onAddLast(raw: ?*anyopaque, name_ptr: [*]const u8, name_len: usize, layout: Layout, data_ptr: ?[*]const u8, data_len: usize) callconv(.c) bool {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        return self.pushAdd(.add_last, .empty, name_ptr[0..name_len], layout, data_ptr, data_len);
    }

    fn onAdd(raw: ?*anyopaque, entity: EntityID, name_ptr: [*]const u8, name_len: usize, layout: Layout, data_ptr: ?[*]const u8, data_len: usize) callconv(.c) bool {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        return self.pushAdd(.add, entity, name_ptr[0..name_len], layout, data_ptr, data_len);
    }

    fn onRemove(raw: ?*anyopaque, entity: EntityID, name_ptr: [*]const u8, name_len: usize) callconv(.c) bool {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        const name = self.gpa.dupe(u8, name_ptr[0..name_len]) catch return false;
        return self.pushLocked(.{
            .kind = .remove,
            .entity = entity,
            .resource_id = .empty,
            .name = name,
            .layout = .from(u0),
            .data = &.{},
        });
    }

    fn pushAdd(self: *Self, kind: CommandKind, entity: EntityID, name_slice: []const u8, layout: Layout, data_ptr: ?[*]const u8, data_len: usize) bool {
        const name = self.gpa.dupe(u8, name_slice) catch return false;
        const data: []u8 = if (data_len != 0) blk: {
            const ptr = data_ptr orelse {
                self.gpa.free(name);
                return false;
            };
            break :blk self.gpa.dupe(u8, ptr[0..data_len]) catch {
                self.gpa.free(name);
                return false;
            };
        } else &.{};

        return self.pushLocked(.{
            .kind = kind,
            .entity = entity,
            .resource_id = .empty,
            .name = name,
            .layout = layout,
            .data = data,
        });
    }
};

fn freeCommand(gpa: Allocator, cmd: Command) void {
    if (cmd.name.len != 0) gpa.free(cmd.name);
    if (cmd.data.len != 0) gpa.free(cmd.data);
}

fn applyCommand(world: *World, gpa: Allocator, cmd: Command, last_spawned: *?EntityID) !void {
    switch (cmd.kind) {
        .spawn => last_spawned.* = try world.spawn(gpa),
        .destroy => {
            if (world.isAlive(cmd.entity)) try world.destroy(gpa, cmd.entity);
        },
        .add_last => {
            const target = last_spawned.* orelse return;
            if (!world.isAlive(target)) return;
            const cid = try world.registerRaw(gpa, cmd.name, cmd.layout);
            const raw: ?[*]const u8 = if (cmd.data.len != 0) cmd.data.ptr else null;
            try world.addComponentRaw(gpa, target, cid, raw);
        },
        .add => {
            if (!world.isAlive(cmd.entity)) return;
            const cid = try world.registerRaw(gpa, cmd.name, cmd.layout);
            const raw: ?[*]const u8 = if (cmd.data.len != 0) cmd.data.ptr else null;
            try world.addComponentRaw(gpa, cmd.entity, cid, raw);
        },
        .remove => {
            if (!world.isAlive(cmd.entity)) return;
            const cid = world.registry.getIdByName(cmd.name) orelse return;
            try world.removeComponent(gpa, cmd.entity, cid);
        },
        .remove_resource => {
            const comp_id: ComponentID = cmd.resource_id.toComponent();
            world.removeResource(gpa, comp_id) catch |err| switch (err) {
                error.ResourceNotFound => return,
                else => return err,
            };
        },
    }
}

test "WorldCommands: flushes spawn, addLast, remove, destroy, and removeResource" {
    const Health = extern struct { hp: i32 };
    const Score = extern struct { points: u32 };

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    var cmds: WorldCommands = .init(gpa, io);
    defer cmds.deinit();

    const api = cmds.asApi();
    try std.testing.expect(api.spawn());
    try std.testing.expect(api.addLast(Health, .{ .hp = 100 }));

    _ = try cmds.flush(&world);

    const health_id = world.registry.getIdByName(@typeName(Health)).?;
    const archs = world.archetypes.getArchetypesWith(health_id);
    try std.testing.expectEqual(@as(usize, 1), archs.len);

    const arch = world.archetypes.get(archs[0]);
    try std.testing.expectEqual(@as(usize, 1), arch.rowCount());

    const spawned = arch.entities.getPtr(0).*;
    try std.testing.expectEqual(@as(i32, 100), world.getComponent(Health, spawned, health_id).?.hp);

    try std.testing.expect(api.remove(spawned, Health));
    _ = try cmds.flush(&world);
    try std.testing.expectEqual(@as(?*Health, null), world.getComponent(Health, spawned, health_id));

    try std.testing.expect(api.destroy(spawned));
    _ = try cmds.flush(&world);
    try std.testing.expect(!world.isAlive(spawned));

    const score_id = try world.register(gpa, Score);
    try world.insertResource(gpa, score_id, Score{ .points = 500 });
    try std.testing.expect(cmds.queueRemoveResource(.fromComponent(score_id)));
    try std.testing.expect(world.resources.contains(score_id));

    _ = try cmds.flush(&world);
    try std.testing.expect(!world.resources.contains(score_id));
}

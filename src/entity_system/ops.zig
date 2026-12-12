const std = @import("std");
const sdk = @import("sdk");
const threads = @import("threads");
const entity_store = @import("entity_store");
const entity_link = @import("entity_link");
const mod = @import("root.zig");

const Allocator = std.mem.Allocator;

const ComponentID = sdk.ComponentID;
const EntityID = sdk.EntityID;

const Affinity = threads.Affinity;
const Priority = threads.Priority;

const World = entity_store.World;

const LinkAccess = entity_link.LinkAccess;

const PLAN_FRONT = mod.PLAN_FRONT;
const PLAN_BACK = mod.PLAN_BACK;
const SystemFn = mod.SystemFn;
const ComponentAccess = mod.ComponentAccess;
const PhaseComp = mod.PhaseComp;
const SystemComp = mod.SystemComp;
const PipelineComp = mod.PipelineComp;

/// Описание создаваемой сущности-фазы.
pub const PhaseDesc = struct {
    /// Имя фазы.
    name: []const u8,
    /// Порядок сортировки среди независимых фаз.
    order: i32 = 0,
    /// Имя фазы, после которой идёт текущая.
    after_phase: []const u8 = "",
    /// Ставить ли барьер после всех систем фазы.
    needs_barrier: bool = false,
    /// Сущность-владелец фазы.
    owner: EntityID = .empty,
    /// Фиксированная частота обновления в Гц (0 = переменная фаза, выполняется раз в кадр).
    fixed_hz: f32 = 0,
};

/// Описание создаваемой сущности-системы.
pub const SystemDesc = struct {
    /// Имя системы.
    name: []const u8,
    /// Имя фазы, в которой запускается система.
    phase_name: []const u8 = "Update",
    /// Коллбэк прямой системы.
    callback: SystemFn = noopSystemFn,
    /// Коллбэк query-системы.
    query_callback: ?sdk.QueryCallback = null,
    /// Пользовательский контекст для `callback`.
    user_ctx: ?*anyopaque = null,
    /// Доступы к компонентам данных.
    components: []const ComponentAccess = &.{},
    /// Обязательные компоненты-фильтры.
    with_components: []const ComponentID = &.{},
    /// Исключаемые компоненты-фильтры.
    without_components: []const ComponentID = &.{},
    /// Доступы через связи сущностей.
    links: []const LinkAccess = &.{},
    /// Приоритет выбора готового узла.
    priority: Priority = .normal,
    /// Привязка к потоку исполнения.
    affinity: Affinity = .any,
    /// Индекс воркера для `.fixed_worker`.
    worker_index: u16 = 0,
    /// Сущность-владелец системы.
    owner: EntityID = .empty,
    /// Запускать ли все страницы одним чанком.
    single_threaded: bool = false,
};

fn noopSystemFn(_: u32, _: u32, _: ?*anyopaque) callconv(.c) void {}

/// Создаёт сущность-фазу с тегом `PLAN_BACK`.
pub fn createPhase(world: *World, gpa: Allocator, desc: PhaseDesc) !EntityID {
    if (desc.name.len == 0) return error.EmptyName;

    const comp_id = try world.register(gpa, PhaseComp);
    const name = try gpa.dupe(u8, desc.name);
    errdefer gpa.free(name);

    const after = if (desc.after_phase.len != 0) try gpa.dupe(u8, desc.after_phase) else "";
    errdefer if (after.len != 0) gpa.free(after);

    const entity = try world.spawn(gpa);
    errdefer world.destroy(gpa, entity) catch {};

    try world.addComponent(gpa, entity, comp_id, PhaseComp{
        .name = name,
        .order = desc.order,
        .after_phase = after,
        .needs_barrier = desc.needs_barrier,
        .owner = desc.owner,
        .fixed_hz = desc.fixed_hz,
    });
    try world.setTagMask(entity, PLAN_BACK);
    return entity;
}

/// Создаёт сущность-систему с тегом `PLAN_BACK`.
pub fn createSystem(world: *World, gpa: Allocator, desc: SystemDesc) !EntityID {
    if (desc.name.len == 0) return error.EmptyName;

    const comp_id = try world.register(gpa, SystemComp);
    const name = try gpa.dupe(u8, desc.name);
    errdefer gpa.free(name);

    const phase = if (desc.phase_name.len != 0) try gpa.dupe(u8, desc.phase_name) else "";
    errdefer if (phase.len != 0) gpa.free(phase);

    const comps: []ComponentAccess = if (desc.components.len != 0) try gpa.dupe(ComponentAccess, desc.components) else &.{};
    errdefer if (comps.len != 0) gpa.free(comps);

    const with_comps: []ComponentID = if (desc.with_components.len != 0) try gpa.dupe(ComponentID, desc.with_components) else &.{};
    errdefer if (with_comps.len != 0) gpa.free(with_comps);

    const without_comps: []ComponentID = if (desc.without_components.len != 0) try gpa.dupe(ComponentID, desc.without_components) else &.{};
    errdefer if (without_comps.len != 0) gpa.free(without_comps);

    const links: []LinkAccess = if (desc.links.len != 0) try gpa.dupe(LinkAccess, desc.links) else &.{};
    errdefer if (links.len != 0) gpa.free(links);

    const entity = try world.spawn(gpa);
    errdefer world.destroy(gpa, entity) catch {};

    try world.addComponent(gpa, entity, comp_id, SystemComp{
        .name = name,
        .phase_name = phase,
        .callback = desc.callback,
        .query_callback = desc.query_callback,
        .user_ctx = desc.user_ctx,
        .components = comps,
        .with_components = with_comps,
        .without_components = without_comps,
        .links = links,
        .priority = desc.priority,
        .affinity = desc.affinity,
        .worker_index = desc.worker_index,
        .owner = desc.owner,
        .single_threaded = desc.single_threaded,
    });
    try world.setTagMask(entity, PLAN_BACK);
    return entity;
}

/// Создаёт сущность-пайплайн с именем `name`.
pub fn createPipeline(world: *World, gpa: Allocator, name: []const u8) !EntityID {
    if (name.len == 0) return error.EmptyName;

    const comp_id = try world.register(gpa, PipelineComp);
    const owned = try gpa.dupe(u8, name);
    errdefer gpa.free(owned);

    const entity = try world.spawn(gpa);
    errdefer world.destroy(gpa, entity) catch {};

    try world.addComponent(gpa, entity, comp_id, PipelineComp{ .name = owned });
    return entity;
}

/// Снимает `PLAN_BACK`, оставляя `PLAN_FRONT` до `swap`.
pub fn retireFromBack(world: *World, entity: EntityID) !void {
    try world.clearTagMask(entity, PLAN_BACK);
}

/// Снимает `PLAN_FRONT`; возвращает `true`, если оба тега пусты.
pub fn releaseFront(world: *World, entity: EntityID) !bool {
    try world.clearTagMask(entity, PLAN_FRONT);
    return !world.hasTagMask(entity, PLAN_FRONT) and !world.hasTagMask(entity, PLAN_BACK);
}

/// Освобождает строки фазы и уничтожает сущность.
pub fn destroyPhase(world: *World, gpa: Allocator, entity: EntityID) !void {
    if (world.registry.getIdByName(@typeName(PhaseComp))) |comp_id| {
        if (world.getComponent(PhaseComp, entity, comp_id)) |phase| {
            phase.deinit(gpa);
        }
    }
    try world.destroy(gpa, entity);
}

/// Освобождает память системы и уничтожает сущность.
pub fn destroySystem(world: *World, gpa: Allocator, entity: EntityID) !void {
    if (world.registry.getIdByName(@typeName(SystemComp))) |comp_id| {
        if (world.getComponent(SystemComp, entity, comp_id)) |sys| {
            sys.deinit(gpa);
        }
    }
    try world.destroy(gpa, entity);
}

/// Освобождает имя пайплайна и уничтожает сущность.
pub fn destroyPipeline(world: *World, gpa: Allocator, entity: EntityID) !void {
    if (world.registry.getIdByName(@typeName(PipelineComp))) |comp_id| {
        if (world.getComponent(PipelineComp, entity, comp_id)) |pipe| {
            pipe.deinit(gpa);
        }
    }
    try world.destroy(gpa, entity);
}

/// Снимает `PLAN_BACK` со всех фаз и систем, созданных `owner`.
pub fn retireByOwner(world: *World, owner: EntityID) !void {
    try retireComponentByOwner(world, SystemComp, owner);
    try retireComponentByOwner(world, PhaseComp, owner);
}

fn retireComponentByOwner(world: *World, comptime Comp: type, owner: EntityID) !void {
    const comp_id = world.registry.getIdByName(@typeName(Comp)) orelse return;
    for (world.archetypes.getArchetypesWith(comp_id)) |arch_idx| {
        const arch = world.archetypes.get(arch_idx);
        const col = arch.getColumn(comp_id) orelse continue;

        var row: usize = 0;
        while (row != arch.rowCount()) : (row += 1) {
            const item: *const Comp = @ptrCast(@alignCast(col.getRawPtr(row)));
            if (!item.owner.eql(owner)) continue;
            try retireFromBack(world, arch.entities.getPtr(row).*);
        }
    }
}

test "entity_system: front/back replacement without leaks" {
    const Dummy = struct {
        fn run(_: u32, _: u32, _: ?*anyopaque) callconv(.c) void {}
    };

    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    const phase = try createPhase(&world, gpa, .{
        .name = "Physics",
        .order = 10,
        .needs_barrier = true,
    });
    const pipe = try createPipeline(&world, gpa, "frame");

    const pos_id: sdk.ComponentID = .fromU64(1);
    const link_id: sdk.ComponentID = .fromU64(2);
    const a1 = try createSystem(&world, gpa, .{
        .name = "physics.step",
        .phase_name = "Physics",
        .callback = Dummy.run,
        .components = &.{.{ .component_id = pos_id, .writable = true }},
        .links = &.{.{ .link_id = link_id, .target_component = pos_id, .writable = false }},
    });

    try world.setTagMask(a1, PLAN_FRONT);
    try std.testing.expect(world.hasTagMask(a1, PLAN_FRONT | PLAN_BACK));

    try retireFromBack(&world, a1);
    const a2 = try createSystem(&world, gpa, .{
        .name = "physics.step",
        .phase_name = "Physics",
        .callback = Dummy.run,
    });

    try std.testing.expect(world.hasTagMask(a1, PLAN_FRONT));
    try std.testing.expect(!world.hasTagMask(a1, PLAN_BACK));
    try std.testing.expect(world.hasTagMask(a2, PLAN_BACK));

    try std.testing.expect(try releaseFront(&world, a1));
    try destroySystem(&world, gpa, a1);
    try std.testing.expect(!world.isAlive(a1));
    try std.testing.expect(world.isAlive(a2));

    try destroySystem(&world, gpa, a2);
    try destroyPhase(&world, gpa, phase);
    try destroyPipeline(&world, gpa, pipe);
}

test "entity_system: component deinit resets state and rejects empty names" {
    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    try std.testing.expectError(error.EmptyName, createPhase(&world, gpa, .{ .name = "" }));
    try std.testing.expectError(error.EmptyName, createPipeline(&world, gpa, ""));

    var phase: PhaseComp = .{
        .name = try gpa.dupe(u8, "Update"),
        .order = 0,
        .after_phase = try gpa.dupe(u8, "Physics"),
        .needs_barrier = false,
        .owner = .empty,
        .fixed_hz = 0,
    };
    phase.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), phase.name.len);
    try std.testing.expectEqual(@as(usize, 0), phase.after_phase.len);

    var sys: SystemComp = .empty;
    sys.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), sys.components.len);

    var pipe: PipelineComp = .{ .name = try gpa.dupe(u8, "main") };
    pipe.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), pipe.name.len);
}

test "entity_system: retireByOwner clears PLAN_BACK only for target owner" {
    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    const owner_a: EntityID = .{ .index = 1, .generation = 1 };
    const owner_b: EntityID = .{ .index = 2, .generation = 1 };

    const p_a = try createPhase(&world, gpa, .{ .name = "A", .owner = owner_a });
    const s_a = try createSystem(&world, gpa, .{ .name = "sys.a", .phase_name = "A", .owner = owner_a });
    const s_b = try createSystem(&world, gpa, .{ .name = "sys.b", .phase_name = "A", .owner = owner_b });

    try retireByOwner(&world, owner_a);

    try std.testing.expect(!world.hasTagMask(p_a, PLAN_BACK));
    try std.testing.expect(!world.hasTagMask(s_a, PLAN_BACK));
    try std.testing.expect(world.hasTagMask(s_b, PLAN_BACK));

    try destroySystem(&world, gpa, s_b);
    try destroySystem(&world, gpa, s_a);
    try destroyPhase(&world, gpa, p_a);
}

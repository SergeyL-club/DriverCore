const std = @import("std");
const sdk = @import("sdk");
const threads = @import("threads");
const entity_store = @import("entity_store");
const entity_system = @import("entity_system");
const entity_package = @import("entity_package");

const Allocator = std.mem.Allocator;

const ComponentID = sdk.ComponentID;
const EntityID = sdk.EntityID;

const Affinity = threads.Affinity;

const World = entity_store.World;

const ComponentAccess = entity_system.ComponentAccess;
const PhaseComp = entity_system.PhaseComp;

const DynLibComp = entity_package.DynLibComp;

const MAX_PKG_PHASES: usize = 16;
const MAX_PKG_SYSTEMS: usize = 64;

/// Читает `schedule` пакета и добавляет фазы и системы в `PLAN_BACK`.
pub fn collectPackageSchedule(world: *World, gpa: Allocator, pkg_entity: EntityID) !void {
    const dyn_id = world.registry.getIdByName(@typeName(DynLibComp)) orelse return;
    const dyn = world.getComponent(DynLibComp, pkg_entity, dyn_id) orelse return;
    const sched_fn = dyn.schedule_fn orelse return;

    var phase_buf = [_]sdk.PhaseEntry{.empty} ** MAX_PKG_PHASES;
    var sys_buf = [_]sdk.SystemEntry{.empty} ** MAX_PKG_SYSTEMS;
    var phases_out: sdk.PhasesOut = .sliceOf(&phase_buf);
    var systems_out: sdk.SystemsOut = .sliceOf(&sys_buf);
    if (!sched_fn(&phases_out, &systems_out)) return error.ScheduleFailed;

    for (phase_buf) |phase| {
        const name = phase.name.atSlice();
        if (name.len == 0) break;
        if (hasBackPhase(world, name)) continue;
        _ = try entity_system.createPhase(world, gpa, .{
            .name = name,
            .order = phase.order,
            .after_phase = phase.after_phase.atSlice(),
            .needs_barrier = phase.needs_barrier,
            .owner = pkg_entity,
            .fixed_hz = phase.fixed_hz,
        });
    }

    for (sys_buf) |entry| {
        if (entry.name.atSlice().len == 0) break;
        _ = try registerQuerySystem(world, gpa, entry, pkg_entity);
    }
}

/// Регистрирует компоненты запроса и создаёт сущность query-системы.
pub fn registerQuerySystem(world: *World, gpa: Allocator, entry: sdk.SystemEntry, owner: EntityID) !EntityID {
    var comps: std.ArrayListUnmanaged(ComponentAccess) = .empty;
    defer comps.deinit(gpa);
    var with_ids: std.ArrayListUnmanaged(ComponentID) = .empty;
    defer with_ids.deinit(gpa);
    var without_ids: std.ArrayListUnmanaged(ComponentID) = .empty;
    defer without_ids.deinit(gpa);

    for (entry.terms.atSlice()) |term| {
        const cid = try world.registerRaw(gpa, term.name.atSlice(), term.layout);
        switch (term.kind) {
            .read, .write => try comps.append(gpa, .{ .component_id = cid, .writable = term.kind == .write }),
            .with => try with_ids.append(gpa, cid),
            .without => try without_ids.append(gpa, cid),
        }
    }

    const affinity: Affinity = switch (entry.affinity) {
        .any => .any,
        .main_thread => .main_thread,
        .fixed_worker => .fixed_worker,
    };

    return entity_system.createSystem(world, gpa, .{
        .name = entry.name.atSlice(),
        .phase_name = entry.phase_name.atSlice(),
        .query_callback = entry.callback,
        .components = comps.items,
        .with_components = with_ids.items,
        .without_components = without_ids.items,
        .single_threaded = entry.single_threaded,
        .affinity = affinity,
        .worker_index = entry.worker_index,
        .owner = owner,
    });
}

fn hasBackPhase(world: *World, name: []const u8) bool {
    const comp_id = world.registry.getIdByName(@typeName(PhaseComp)) orelse return false;
    for (world.archetypes.getArchetypesWith(comp_id)) |arch_idx| {
        const arch = world.archetypes.get(arch_idx);
        const col = arch.getColumn(comp_id) orelse continue;
        var row: usize = 0;
        while (row != arch.rowCount()) : (row += 1) {
            const entity = arch.entities.getPtr(row).*;
            if (!world.hasTagMask(entity, entity_system.PLAN_BACK)) continue;
            const phase: *const PhaseComp = @ptrCast(@alignCast(col.getRawPtr(row)));
            if (std.mem.eql(u8, phase.name, name)) return true;
        }
    }
    return false;
}

test "package_schedule: registers query terms, affinity, and single_threaded" {
    const Pos = extern struct { x: f32, y: f32 };
    const Active = extern struct {};
    const Frozen = extern struct {};

    const Q = sdk.QuerySchema(&.{
        .write(Pos),
        .with(Active),
        .without(Frozen),
    });
    const Callbacks = struct {
        fn run(_: Q.View) callconv(.c) void {}
    };

    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    const owner: EntityID = .{ .index = 7, .generation = 1 };
    const entry: sdk.SystemEntry = .{
        .name = .sliceOf("demo.move"),
        .phase_name = .sliceOf("Update"),
        .callback = @ptrCast(&Callbacks.run),
        .terms = .sliceOf(Q.terms),
        .single_threaded = true,
        .affinity = .fixed_worker,
        .worker_index = 2,
    };

    const sys_ent = try registerQuerySystem(&world, gpa, entry, owner);
    const comp_id = world.registry.getIdByName(@typeName(entity_system.SystemComp)).?;
    const sys = world.getComponent(entity_system.SystemComp, sys_ent, comp_id).?;

    try std.testing.expectEqual(@as(usize, 1), sys.components.len);
    try std.testing.expect(sys.components[0].writable);
    try std.testing.expectEqual(@as(usize, 1), sys.with_components.len);
    try std.testing.expectEqual(@as(usize, 1), sys.without_components.len);
    try std.testing.expect(sys.single_threaded);
    try std.testing.expectEqual(Affinity.fixed_worker, sys.affinity);
    try std.testing.expectEqual(@as(u16, 2), sys.worker_index);
    try std.testing.expect(sys.owner.eql(owner));

    try entity_system.destroySystem(&world, gpa, sys_ent);
}

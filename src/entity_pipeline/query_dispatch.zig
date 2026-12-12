const std = @import("std");
const sdk = @import("sdk");
const entity_store = @import("entity_store");
const entity_system = @import("entity_system");

const Allocator = std.mem.Allocator;

const ComponentID = sdk.ComponentID;
const EntityID = sdk.EntityID;

const World = entity_store.World;

const SystemComp = entity_system.SystemComp;

/// Снимок одной подходящей страницы архетипа.
pub const PageTarget = struct {
    arch_idx: usize,
    page_idx: usize,
};

/// Привязка одной query-системы к `World` и её фильтру.
pub const QueryBinding = struct {
    world: *World,
    dispatch: *const QueryDispatch,
    callback: sdk.QueryCallback,
    data_components: []ComponentID,
    with_components: []ComponentID,
    without_components: []ComponentID,
    pages: []PageTarget,

    pub fn deinit(self: *QueryBinding, gpa: Allocator) void {
        if (self.data_components.len != 0) gpa.free(self.data_components);
        if (self.with_components.len != 0) gpa.free(self.with_components);
        if (self.without_components.len != 0) gpa.free(self.without_components);
        if (self.pages.len != 0) gpa.free(self.pages);
        self.* = undefined;
    }
};

/// Общее состояние прогона query-систем одного пайплайна.
pub const QueryDispatch = struct {
    pub const Self = @This();

    dt: f32,
    bindings: []QueryBinding,

    pub const empty: Self = .{
        .dt = 0,
        .bindings = &.{},
    };

    pub fn deinit(self: *Self, gpa: Allocator) void {
        for (self.bindings) |*b| b.deinit(gpa);
        if (self.bindings.len != 0) gpa.free(self.bindings);
        self.* = .empty;
    }
};

/// Стабильный указатель на `QueryDispatch` (переживает переезд архетипа).
pub const DispatchPtr = struct {
    ptr: ?*QueryDispatch = null,

    pub fn deinit(self: *DispatchPtr, gpa: Allocator) void {
        if (self.ptr) |d| {
            d.deinit(gpa);
            gpa.destroy(d);
            self.ptr = null;
        }
    }
};

/// Собирает `QueryBinding` и снимок подходящих страниц.
pub fn initBinding(gpa: Allocator, world: *World, dispatch: *const QueryDispatch, sys: *const SystemComp) Allocator.Error!QueryBinding {
    const data_ids = try gpa.alloc(ComponentID, sys.components.len);
    errdefer gpa.free(data_ids);
    for (sys.components, 0..) |acc, i| {
        data_ids[i] = acc.component_id;
    }

    const with_ids: []ComponentID = if (sys.with_components.len != 0) try gpa.dupe(ComponentID, sys.with_components) else &.{};
    errdefer if (with_ids.len != 0) gpa.free(with_ids);

    const without_ids: []ComponentID = if (sys.without_components.len != 0) try gpa.dupe(ComponentID, sys.without_components) else &.{};
    errdefer if (without_ids.len != 0) gpa.free(without_ids);

    var binding: QueryBinding = .{
        .world = world,
        .dispatch = dispatch,
        .callback = sys.query_callback.?,
        .data_components = data_ids,
        .with_components = with_ids,
        .without_components = without_ids,
        .pages = &.{},
    };
    errdefer binding.deinit(gpa);

    binding.pages = try collectPageTargets(gpa, world, &binding);
    return binding;
}

/// C-ABI вход в `threads.Graph`: обрабатывает страницу `item_index` или пустой вызов.
pub fn runBinding(_: u32, item_index: u32, raw: ?*anyopaque) callconv(.c) void {
    const b: *const QueryBinding = @ptrCast(@alignCast(raw.?));
    if (b.data_components.len == 0 and b.with_components.len == 0 and b.without_components.len == 0) {
        if (item_index != 0) return;
        const empty_ids: [0]EntityID = .{};
        const empty_cols: [0][*]u8 = .{};
        const batch: sdk.PageBatch = .{
            .entities = &empty_ids,
            .columns = &empty_cols,
            .column_count = 0,
            .len = 0,
            .dt = b.dispatch.dt,
        };
        b.callback(&batch);
        return;
    }

    if (item_index >= b.pages.len) return;
    const target = b.pages[item_index];
    const arch = b.world.archetypes.get(target.arch_idx);
    if (target.page_idx >= arch.pageCount()) return;

    const entities = arch.getPageEntities(target.page_idx);
    if (entities.len == 0) return;

    var col_ptrs: [16][*]u8 = undefined;
    for (b.data_components, 0..) |cid, i| {
        const col = arch.getColumn(cid) orelse return;
        const view = col.pageView(target.page_idx);
        col_ptrs[i] = view.ptr;
    }

    const batch: sdk.PageBatch = .{
        .entities = entities.ptr,
        .columns = &col_ptrs,
        .column_count = b.data_components.len,
        .len = entities.len,
        .dt = b.dispatch.dt,
    };
    b.callback(&batch);
}

fn collectPageTargets(gpa: Allocator, world: *World, b: *const QueryBinding) Allocator.Error![]PageTarget {
    const seed = seedComponent(b) orelse return &.{};
    var out: std.ArrayListUnmanaged(PageTarget) = .empty;
    errdefer out.deinit(gpa);

    for (world.archetypes.getArchetypesWith(seed)) |arch_idx| {
        const arch = world.archetypes.get(arch_idx);
        if (!matchesArchetype(arch, b)) continue;

        var page_idx: usize = 0;
        while (page_idx != arch.pageCount()) : (page_idx += 1) {
            try out.append(gpa, .{ .arch_idx = arch_idx, .page_idx = page_idx });
        }
    }
    return out.toOwnedSlice(gpa);
}

fn seedComponent(b: *const QueryBinding) ?ComponentID {
    if (b.data_components.len != 0) return b.data_components[0];
    if (b.with_components.len != 0) return b.with_components[0];
    return null;
}

fn matchesArchetype(arch: *const entity_store.Archetype, b: *const QueryBinding) bool {
    for (b.data_components) |cid| {
        if (!arch.hasComponent(cid)) return false;
    }
    for (b.with_components) |cid| {
        if (!arch.hasComponent(cid)) return false;
    }
    for (b.without_components) |cid| {
        if (arch.hasComponent(cid)) return false;
    }
    return true;
}

/// Устанавливает `dt` для следующего прогона пайплайна.
pub fn setDispatchDt(world: *World, pipeline: EntityID, dt: f32) void {
    const comp_id = world.registry.getIdByName(@typeName(DispatchPtr)) orelse return;
    if (world.getComponent(DispatchPtr, pipeline, comp_id)) |holder| {
        if (holder.ptr) |d| d.dt = dt;
    }
}

/// Обновляет `pages` у query-систем; `true`, если нужен `buildPlan`.
pub fn refreshDispatchPages(world: *World, gpa: Allocator, pipeline: EntityID) Allocator.Error!bool {
    const comp_id = world.registry.getIdByName(@typeName(DispatchPtr)) orelse return false;
    const holder = world.getComponent(DispatchPtr, pipeline, comp_id) orelse return false;
    const dispatch = holder.ptr orelse return false;

    var needs_rebuild = false;
    for (dispatch.bindings) |*binding| {
        const prev_len = binding.pages.len;
        const next_pages = try collectPageTargets(gpa, binding.world, binding);
        if (binding.pages.len != 0) gpa.free(binding.pages);
        binding.pages = next_pages;
        if (next_pages.len != prev_len) needs_rebuild = true;
    }
    return needs_rebuild;
}

test "query_dispatch: refreshDispatchPages signals rebuild when page count changes" {
    const Item = extern struct { value: u32 };

    const Q = sdk.QuerySchema(&.{.write(Item)});
    const Callbacks = struct {
        fn touch(_: Q.View) callconv(.c) void {}
    };

    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, 2);
    defer world.deinit(gpa);

    const item_id = try world.register(gpa, Item);
    const e0 = try world.spawn(gpa);
    try world.addComponent(gpa, e0, item_id, Item{ .value = 1 });

    const pipe = try entity_system.createPipeline(&world, gpa, "frame");
    const phase = try entity_system.createPhase(&world, gpa, .{ .name = "Update", .order = 1 });
    const sys = try entity_system.createSystem(&world, gpa, .{
        .name = "touch",
        .phase_name = "Update",
        .query_callback = @ptrCast(&Callbacks.touch),
        .components = &.{.{ .component_id = item_id, .writable = true }},
    });

    const build = @import("pipeline_build.zig");
    const plan = try build.buildPlan(&world, gpa);
    try build.attachPlan(&world, gpa, pipe, plan);
    try build.swapPlan(&world, gpa);

    const e1 = try world.spawn(gpa);
    try world.addComponent(gpa, e1, item_id, Item{ .value = 2 });
    try std.testing.expect(!try refreshDispatchPages(&world, gpa, pipe));

    var extra: [4]EntityID = undefined;
    for (&extra, 0..) |*slot, i| {
        const e = try world.spawn(gpa);
        try world.addComponent(gpa, e, item_id, Item{ .value = @intCast(i + 3) });
        slot.* = e;
    }
    try std.testing.expect(try refreshDispatchPages(&world, gpa, pipe));

    for (extra) |e| try world.destroy(gpa, e);
    try std.testing.expect(try refreshDispatchPages(&world, gpa, pipe));

    build.deinitPlan(&world, gpa, pipe);
    try entity_system.destroySystem(&world, gpa, sys);
    try entity_system.destroyPhase(&world, gpa, phase);
    try entity_system.destroyPipeline(&world, gpa, pipe);
}

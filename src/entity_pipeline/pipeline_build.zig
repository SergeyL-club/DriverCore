const std = @import("std");
const sdk = @import("sdk");
const threads = @import("threads");
const entity_store = @import("entity_store");
const entity_system = @import("entity_system");
const qd = @import("query_dispatch.zig");

const Allocator = std.mem.Allocator;

const EntityID = sdk.EntityID;

const Edge = threads.Edge;
const Graph = threads.Graph;
const NodeDesc = threads.NodeDesc;

const World = entity_store.World;

const PLAN_BACK = entity_system.PLAN_BACK;
const PLAN_FRONT = entity_system.PLAN_FRONT;
const PhaseComp = entity_system.PhaseComp;
const SystemComp = entity_system.SystemComp;

const PhaseEntry = struct {
    name: []const u8,
    order: i32,
    after_phase: []const u8,
    needs_barrier: bool,
    fixed_hz: f32,
};

/// Метаданные узла для поддержки fixed timestep.
pub const NodeMeta = struct {
    /// Является ли узел частью fixed-фазы.
    is_fixed: bool,
    /// Частота fixed-фазы в Гц (0 для обычных фаз).
    fixed_hz: f32,
    /// Имя фазы, к которой принадлежит узел.
    phase_name: []const u8,
};

const AccessTrack = struct {
    comp_id: u64,
    last_writer: ?u32,
    readers: std.ArrayListUnmanaged(u32),
};

/// Собранный план пайплайна: граф, состояние query-систем и метаданные узлов для fixed timestep.
pub const BuiltPlan = struct {
    pub const Self = @This();

    graph: Graph,
    dispatch: ?*qd.QueryDispatch,
    node_meta: []NodeMeta,

    pub const empty: Self = .{
        .graph = .{
            .nodes = &.{},
            .edge_targets = &.{},
            .states = &.{},
        },
        .dispatch = null,
        .node_meta = &.{},
    };

    pub fn deinit(self: *Self, gpa: Allocator) void {
        self.graph.deinit(gpa);
        if (self.dispatch) |d| {
            d.deinit(gpa);
            gpa.destroy(d);
        }
        if (self.node_meta.len != 0) gpa.free(self.node_meta);
        self.* = .empty;
    }
};



/// Собирает `threads.Graph` из фаз и систем с `PLAN_BACK`.
pub fn buildGraph(world: *World, gpa: Allocator) !Graph {
    var plan = try buildPlan(world, gpa);
    defer plan.deinit(gpa);
    return plan.graph;
}

/// Собирает единый план: граф, диспетчер и метаданные узлов.
pub fn buildPlan(world: *World, gpa: Allocator) !BuiltPlan {
    var phases: std.ArrayListUnmanaged(PhaseEntry) = .empty;
    defer phases.deinit(gpa);
    try collectBackPhases(world, gpa, &phases);

    const ordered = try orderPhases(gpa, phases.items);
    defer gpa.free(ordered);

    var systems: std.ArrayListUnmanaged(*const SystemComp) = .empty;
    defer systems.deinit(gpa);
    try collectBackSystems(world, gpa, &systems);

    const dispatch = try gpa.create(qd.QueryDispatch);
    dispatch.* = .empty;
    errdefer {
        dispatch.deinit(gpa);
        gpa.destroy(dispatch);
    }

    try allocBindingSlots(gpa, world, dispatch, systems.items);

    // Компилируем план с метаданными узлов
    const plan = try compileOrderedPlanWithMeta(gpa, world, dispatch, phases.items, ordered, systems.items);
    return plan;
}

const DEFAULT_PAGE_GRAIN: u32 = 16;

fn allocBindingSlots(gpa: Allocator, world: *World, dispatch: *qd.QueryDispatch, systems: []const *const SystemComp) Allocator.Error!void {
    var query_count: usize = 0;
    for (systems) |sys| {
        if (sys.query_callback != null) query_count += 1;
    }
    if (query_count == 0) return;

    const buf = try gpa.alloc(qd.QueryBinding, query_count);
    for (buf) |*slot| {
        slot.* = .{
            .world = world,
            .dispatch = dispatch,
            .callback = noopQueryCallback,
            .data_components = &.{},
            .with_components = &.{},
            .without_components = &.{},
            .pages = &.{},
        };
    }
    dispatch.bindings = buf;
}

fn compileOrderedPlanWithMeta(gpa: Allocator, world: *World, dispatch: *qd.QueryDispatch, phases: []const PhaseEntry, ordered: []const usize, systems: []const *const SystemComp) !BuiltPlan {
    var nodes: std.ArrayListUnmanaged(NodeDesc) = .empty;
    defer nodes.deinit(gpa);
    var edges: std.ArrayListUnmanaged(Edge) = .empty;
    defer edges.deinit(gpa);
    var node_meta: std.ArrayListUnmanaged(NodeMeta) = .empty;
    defer node_meta.deinit(gpa);

    var tracks: std.ArrayListUnmanaged(AccessTrack) = .empty;
    defer deinitTracks(gpa, &tracks);

    var binding_idx: usize = 0;
    var prev_barrier: ?u32 = null;

    for (ordered) |phase_idx| {
        const phase = phases[phase_idx];
        const phase_start = nodes.items.len;

        for (systems) |sys| {
            if (!matchesPhase(sys.phase_name, phase.name)) continue;

            var node_func = sys.callback;
            var node_ctx = sys.user_ctx;
            var item_count: u32 = 1;
            var grain: u32 = 1;
            if (sys.query_callback != null) {
                dispatch.bindings[binding_idx] = try qd.initBinding(gpa, world, dispatch, sys);
                const binding = &dispatch.bindings[binding_idx];
                node_func = qd.runBinding;
                node_ctx = binding;
                if (sys.single_threaded) {
                    if (binding.pages.len == 0) {
                        item_count = 1;
                        grain = 1;
                    } else {
                        item_count = @intCast(binding.pages.len);
                        grain = item_count;
                    }
                } else {
                    item_count = @intCast(binding.pages.len);
                    grain = DEFAULT_PAGE_GRAIN;
                }
                binding_idx += 1;
            }

            const node_idx: u32 = @intCast(nodes.items.len);
            try nodes.append(gpa, .{
                .func = node_func,
                .ctx = node_ctx,
                .item_count = item_count,
                .grain = grain,
                .priority = sys.priority,
                .affinity = sys.affinity,
                .worker_index = sys.worker_index,
            });

            // Сохраняем метаданные узла для fixed timestep
            try node_meta.append(gpa, .{
                .is_fixed = phase.fixed_hz > 0,
                .fixed_hz = phase.fixed_hz,
                .phase_name = phase.name,
            });

            if (prev_barrier) |barrier_idx| {
                try edges.append(gpa, .{ .before = barrier_idx, .after = node_idx });
            }
            try recordSystemAccesses(gpa, &tracks, &edges, node_idx, sys);
        }

        if (phase.needs_barrier and nodes.items.len != phase_start) {
            const barrier_idx: u32 = @intCast(nodes.items.len);
            try nodes.append(gpa, .{
                .func = null,
                .ctx = null,
                .item_count = 0,
                .grain = 0,
                .priority = .normal,
                .affinity = .any,
                .worker_index = 0,
            });

            // Барьеры не являются fixed
            try node_meta.append(gpa, .{
                .is_fixed = false,
                .fixed_hz = 0,
                .phase_name = phase.name,
            });

            var i = phase_start;
            while (i != barrier_idx) : (i += 1) {
                try edges.append(gpa, .{ .before = @intCast(i), .after = barrier_idx });
            }
            resetTracks(&tracks);
            prev_barrier = barrier_idx;
        }
    }

    const graph = try Graph.compile(gpa, .{
        .nodes = nodes.items.ptr,
        .node_count = @intCast(nodes.items.len),
        .edges = edges.items.ptr,
        .edge_count = @intCast(edges.items.len),
    });

    const meta_slice = try node_meta.toOwnedSlice(gpa);
    return .{ .graph = graph, .dispatch = dispatch, .node_meta = meta_slice };
}

fn noopQueryCallback(_: *const sdk.PageBatch) callconv(.c) void {}

/// Вешает `graph` компонентом на сущность пайплайна.
pub fn attachGraph(world: *World, gpa: Allocator, pipeline: EntityID, graph: Graph) !void {
    const graph_id = try world.register(gpa, Graph);
    if (world.getComponent(Graph, pipeline, graph_id)) |existing| {
        existing.deinit(gpa);
        existing.* = graph;
        return;
    }
    try world.addComponent(gpa, pipeline, graph_id, graph);
}

/// Компонент для хранения плана на пайплайне.
const PlanComp = struct {
    pub const Self = @This();

    graph: Graph,
    node_meta: []NodeMeta,

    pub const empty: Self = .{
        .graph = .{
            .nodes = &.{},
            .edge_targets = &.{},
            .states = &.{},
        },
        .node_meta = &.{},
    };

    pub fn deinit(self: *Self, gpa: Allocator) void {
        self.graph.deinit(gpa);
        if (self.node_meta.len != 0) gpa.free(self.node_meta);
        self.* = .empty;
    }
};

/// Вешает `BuiltPlan` на сущность пайплайна.
pub fn attachPlan(world: *World, gpa: Allocator, pipeline: EntityID, plan: BuiltPlan) !void {
    // Регистрируем компонент для хранения графа и метаданных
    const plan_comp_id = try world.register(gpa, PlanComp);
    if (world.getComponent(PlanComp, pipeline, plan_comp_id)) |existing| {
        existing.deinit(gpa);
        existing.* = .{
            .graph = plan.graph,
            .node_meta = plan.node_meta,
        };
    } else {
        try world.addComponent(gpa, pipeline, plan_comp_id, PlanComp{
            .graph = plan.graph,
            .node_meta = plan.node_meta,
        });
    }

    // Регистрируем DispatchPtr
    const disp_id = try world.register(gpa, qd.DispatchPtr);
    if (world.getComponent(qd.DispatchPtr, pipeline, disp_id)) |existing| {
        existing.deinit(gpa);
        existing.ptr = plan.dispatch;
    } else {
        try world.addComponent(gpa, pipeline, disp_id, qd.DispatchPtr{ .ptr = plan.dispatch });
    }
}

/// Освобождает `Graph` на сущности пайплайна.
pub fn deinitGraph(world: *World, gpa: Allocator, pipeline: EntityID) void {
    const graph_id = world.registry.getIdByName(@typeName(Graph)) orelse return;
    if (world.getComponent(Graph, pipeline, graph_id)) |graph| {
        graph.deinit(gpa);
    }
}

/// Освобождает `PlanComp` и `DispatchPtr` на сущности пайплайна.
pub fn deinitPlan(world: *World, gpa: Allocator, pipeline: EntityID) void {
    const plan_comp_id = world.registry.getIdByName(@typeName(PlanComp)) orelse return;
    if (world.getComponent(PlanComp, pipeline, plan_comp_id)) |plan| {
        plan.deinit(gpa);
    }

    const disp_id = world.registry.getIdByName(@typeName(qd.DispatchPtr)) orelse return;
    if (world.getComponent(qd.DispatchPtr, pipeline, disp_id)) |holder| {
        holder.deinit(gpa);
    }
}

/// Переключает `PLAN_FRONT` на актуальный `PLAN_BACK` и чистит осиротевшие.
pub fn swapPlan(world: *World, gpa: Allocator) !void {
    try swapByComponent(world, gpa, PhaseComp, entity_system.destroyPhase);
    try swapByComponent(world, gpa, SystemComp, entity_system.destroySystem);
}

/// Структура для возврата плана из пайплайна.
pub const PlanRef = struct {
    graph: *Graph,
    dispatch: ?*qd.QueryDispatch,
    node_meta: []const NodeMeta,
};

/// Получает план из пайплайна (граф, диспетчер, метаданные узлов).
pub fn getPlan(world: *World, pipeline: EntityID) ?PlanRef {
    const plan_comp_id = world.registry.getIdByName(@typeName(PlanComp)) orelse return null;
    if (world.getComponent(PlanComp, pipeline, plan_comp_id)) |plan| {
        const disp_id = world.registry.getIdByName(@typeName(qd.DispatchPtr)) orelse return null;
        var dispatch: ?*qd.QueryDispatch = null;
        if (world.getComponent(qd.DispatchPtr, pipeline, disp_id)) |holder| {
            dispatch = holder.ptr;
        }
        return .{ .graph = &plan.graph, .dispatch = dispatch, .node_meta = plan.node_meta };
    }
    return null;
}

fn swapByComponent(world: *World, gpa: Allocator, comptime Comp: type, destroyFn: *const fn (*World, Allocator, EntityID) anyerror!void) !void {
    const comp_id = world.registry.getIdByName(@typeName(Comp)) orelse return;
    var orphan: std.ArrayListUnmanaged(EntityID) = .empty;
    defer orphan.deinit(gpa);

    for (world.archetypes.getArchetypesWith(comp_id)) |arch_idx| {
        const arch = world.archetypes.get(arch_idx);
        var row: usize = 0;
        while (row != arch.rowCount()) : (row += 1) {
            const entity = arch.entities.getPtr(row).*;
            const has_back = world.hasTagMask(entity, PLAN_BACK);
            if (world.hasTagMask(entity, PLAN_FRONT) and !has_back) {
                if (try entity_system.releaseFront(world, entity)) {
                    try orphan.append(gpa, entity);
                }
            }
            if (has_back) {
                try world.setTagMask(entity, PLAN_FRONT);
            }
        }
    }

    for (orphan.items) |entity| {
        if (world.isAlive(entity)) try destroyFn(world, gpa, entity);
    }
}

fn collectBackPhases(world: *World, gpa: Allocator, out: *std.ArrayListUnmanaged(PhaseEntry)) Allocator.Error!void {
    const comp_id = world.registry.getIdByName(@typeName(PhaseComp)) orelse return;
    for (world.archetypes.getArchetypesWith(comp_id)) |arch_idx| {
        const arch = world.archetypes.get(arch_idx);
        const col = arch.getColumn(comp_id) orelse continue;
        var row: usize = 0;
        while (row != arch.rowCount()) : (row += 1) {
            const entity = arch.entities.getPtr(row).*;
            if (!world.hasTagMask(entity, PLAN_BACK)) continue;
            const phase: *const PhaseComp = @ptrCast(@alignCast(col.getRawPtr(row)));
            try out.append(gpa, .{
                .name = phase.name,
                .order = phase.order,
                .after_phase = phase.after_phase,
                .needs_barrier = phase.needs_barrier,
                .fixed_hz = phase.fixed_hz,
            });
        }
    }
}

fn collectBackSystems(world: *World, gpa: Allocator, out: *std.ArrayListUnmanaged(*const SystemComp)) Allocator.Error!void {
    const comp_id = world.registry.getIdByName(@typeName(SystemComp)) orelse return;
    for (world.archetypes.getArchetypesWith(comp_id)) |arch_idx| {
        const arch = world.archetypes.get(arch_idx);
        const col = arch.getColumn(comp_id) orelse continue;
        var row: usize = 0;
        while (row != arch.rowCount()) : (row += 1) {
            const entity = arch.entities.getPtr(row).*;
            if (!world.hasTagMask(entity, PLAN_BACK)) continue;
            const sys: *const SystemComp = @ptrCast(@alignCast(col.getRawPtr(row)));
            try out.append(gpa, sys);
        }
    }
}

fn orderPhases(gpa: Allocator, phases: []const PhaseEntry) ![]usize {
    const n = phases.len;
    const in_deg = try gpa.alloc(usize, n);
    defer gpa.free(in_deg);
    @memset(in_deg, 0);

    const after_idx = try gpa.alloc(?usize, n);
    defer gpa.free(after_idx);
    @memset(after_idx, null);

    for (phases, 0..) |phase, i| {
        if (phase.after_phase.len == 0) continue;
        for (phases, 0..) |target, j| {
            if (i != j and std.mem.eql(u8, target.name, phase.after_phase)) {
                after_idx[i] = j;
                in_deg[i] += 1;
                break;
            }
        }
    }

    const placed = try gpa.alloc(bool, n);
    defer gpa.free(placed);
    @memset(placed, false);

    const out = try gpa.alloc(usize, n);
    errdefer gpa.free(out);

    var done: usize = 0;
    while (done != n) : (done += 1) {
        var best: ?usize = null;
        for (phases, 0..) |phase, i| {
            if (placed[i] or in_deg[i] != 0) continue;
            if (best == null or phase.order < phases[best.?].order) best = i;
        }
        const pick = best orelse return error.CyclicDependency;
        placed[pick] = true;
        out[done] = pick;
        for (after_idx, 0..) |dep, i| {
            if (dep == pick) in_deg[i] -= 1;
        }
    }
    return out;
}

fn matchesPhase(sys_phase: []const u8, phase_name: []const u8) bool {
    if (sys_phase.len == 0) return std.mem.eql(u8, phase_name, "Update");
    return std.mem.eql(u8, sys_phase, phase_name);
}

fn recordSystemAccesses(gpa: Allocator, tracks: *std.ArrayListUnmanaged(AccessTrack), edges: *std.ArrayListUnmanaged(Edge), node_idx: u32, sys: *const SystemComp) Allocator.Error!void {
    for (sys.components) |acc| {
        try touchResource(gpa, tracks, edges, node_idx, acc.component_id.id, acc.writable);
    }
    for (sys.links) |lnk| {
        try touchResource(gpa, tracks, edges, node_idx, lnk.target_component.id, lnk.writable);
    }
}

fn touchResource(gpa: Allocator, tracks: *std.ArrayListUnmanaged(AccessTrack), edges: *std.ArrayListUnmanaged(Edge), node_idx: u32, comp_id: u64, writable: bool) Allocator.Error!void {
    const track = try findOrAddTrack(gpa, tracks, comp_id);
    if (writable) {
        if (track.last_writer) |writer| {
            if (writer != node_idx) try edges.append(gpa, .{ .before = writer, .after = node_idx });
        }
        for (track.readers.items) |reader| {
            if (reader != node_idx) try edges.append(gpa, .{ .before = reader, .after = node_idx });
        }
        track.readers.clearRetainingCapacity();
        track.last_writer = node_idx;
        return;
    }

    if (track.last_writer) |writer| {
        if (writer != node_idx) try edges.append(gpa, .{ .before = writer, .after = node_idx });
    }
    try track.readers.append(gpa, node_idx);
}

fn findOrAddTrack(gpa: Allocator, tracks: *std.ArrayListUnmanaged(AccessTrack), comp_id: u64) Allocator.Error!*AccessTrack {
    for (tracks.items) |*t| {
        if (t.comp_id == comp_id) return t;
    }
    try tracks.append(gpa, .{ .comp_id = comp_id, .last_writer = null, .readers = .empty });
    return &tracks.items[tracks.items.len - 1];
}

fn resetTracks(tracks: *std.ArrayListUnmanaged(AccessTrack)) void {
    for (tracks.items) |*t| {
        t.last_writer = null;
        t.readers.clearRetainingCapacity();
    }
}

fn deinitTracks(gpa: Allocator, tracks: *std.ArrayListUnmanaged(AccessTrack)) void {
    for (tracks.items) |*t| t.readers.deinit(gpa);
    tracks.deinit(gpa);
}

test "entity_pipeline: builds Graph from PLAN_BACK, runs on ThreadManager, and swaps" {
    const Log = struct {
        step: std.atomic.Value(u32) = .init(0),
        write_at: std.atomic.Value(u32) = .init(99),
        read_at: std.atomic.Value(u32) = .init(99),
        late_at: std.atomic.Value(u32) = .init(99),

        fn writeSys(_: u32, _: u32, raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.write_at.store(self.step.fetchAdd(1, .acq_rel), .release);
        }

        fn readSys(_: u32, _: u32, raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.read_at.store(self.step.fetchAdd(1, .acq_rel), .release);
        }

        fn lateSys(_: u32, _: u32, raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.late_at.store(self.step.fetchAdd(1, .acq_rel), .release);
        }
    };

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    const pos_id: sdk.ComponentID = .fromU64(10);
    const pipe = try entity_system.createPipeline(&world, gpa, "frame");
    const p_update = try entity_system.createPhase(&world, gpa, .{
        .name = "Update",
        .order = 20,
        .needs_barrier = true,
    });
    const p_post = try entity_system.createPhase(&world, gpa, .{
        .name = "Post",
        .order = 1,
        .after_phase = "Update",
    });

    var log_state: Log = .{};
    const s_write = try entity_system.createSystem(&world, gpa, .{
        .name = "write_pos",
        .phase_name = "Update",
        .callback = Log.writeSys,
        .user_ctx = &log_state,
        .components = &.{.{ .component_id = pos_id, .writable = true }},
        .priority = .low,
    });
    const s_read = try entity_system.createSystem(&world, gpa, .{
        .name = "read_pos",
        .phase_name = "Update",
        .callback = Log.readSys,
        .user_ctx = &log_state,
        .components = &.{.{ .component_id = pos_id, .writable = false }},
        .priority = .critical,
    });
    const s_late = try entity_system.createSystem(&world, gpa, .{
        .name = "post_step",
        .phase_name = "Post",
        .callback = Log.lateSys,
        .user_ctx = &log_state,
        .priority = .critical,
    });

    // Используем новый единый план API
    const plan = try buildPlan(&world, gpa);
    try attachPlan(&world, gpa, pipe, plan);
    try swapPlan(&world, gpa);

    var tm: threads.ThreadManager = .empty;
    try tm.init(gpa, io, 2);
    defer tm.deinit(gpa, io);

    // Получаем план
    const plan_ref = getPlan(&world, pipe) orelse {
        try std.testing.expect(false); // план должен существовать
        unreachable;
    };
    const graph = plan_ref.graph;
    const dispatch = plan_ref.dispatch orelse {
        try std.testing.expect(false); // диспетчер должен существовать
        unreachable;
    };
    dispatch.dt = 1.0 / 60.0;

    try tm.run(gpa, io, graph);

    // Конфликт write -> read и after_phase держат порядок вопреки priority
    try std.testing.expectEqual(@as(u32, 0), log_state.write_at.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), log_state.read_at.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), log_state.late_at.load(.acquire));

    // Снимаем back у s_write: после swapPlan осиротевшая сущность удаляется
    try entity_system.retireFromBack(&world, s_write);
    // Перестраиваем план
    const new_plan = try buildPlan(&world, gpa);
    try attachPlan(&world, gpa, pipe, new_plan);
    try swapPlan(&world, gpa);
    try std.testing.expect(!world.isAlive(s_write));

    deinitPlan(&world, gpa, pipe);
    try entity_system.destroySystem(&world, gpa, s_read);
    try entity_system.destroySystem(&world, gpa, s_late);
    try entity_system.destroyPhase(&world, gpa, p_update);
    try entity_system.destroyPhase(&world, gpa, p_post);
    try entity_system.destroyPipeline(&world, gpa, pipe);
}

test "entity_pipeline: query_callback filters with and without components" {
    const Pos = extern struct { x: f32, y: f32 };
    const Active = struct {};
    const Frozen = struct {};

    const Q = sdk.QuerySchema(&.{
        .write(Pos),
        .with(Active),
        .without(Frozen),
    });
    const Step = struct {
        fn advance(view: Q.View) callconv(.c) void {
            for (view.write(Pos)) |*pos| {
                pos.x += 10.0 * view.dt();
            }
        }
    };

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    const pos_id = try world.register(gpa, Pos);
    const active_id = try world.register(gpa, Active);
    const frozen_id = try world.register(gpa, Frozen);

    const e_moving = try world.spawn(gpa);
    try world.addComponent(gpa, e_moving, pos_id, Pos{ .x = 1.0, .y = 0.0 });
    try world.addComponent(gpa, e_moving, active_id, Active{});

    const e_frozen = try world.spawn(gpa);
    try world.addComponent(gpa, e_frozen, pos_id, Pos{ .x = 1.0, .y = 0.0 });
    try world.addComponent(gpa, e_frozen, active_id, Active{});
    try world.addComponent(gpa, e_frozen, frozen_id, Frozen{});

    const e_inactive = try world.spawn(gpa);
    try world.addComponent(gpa, e_inactive, pos_id, Pos{ .x = 1.0, .y = 0.0 });

    const pipe = try entity_system.createPipeline(&world, gpa, "frame");
    const phase = try entity_system.createPhase(&world, gpa, .{ .name = "Update", .order = 1 });
    const sys = try entity_system.createSystem(&world, gpa, .{
        .name = "move",
        .phase_name = "Update",
        .query_callback = @ptrCast(&Step.advance),
        .components = &.{.{ .component_id = pos_id, .writable = true }},
        .with_components = &.{active_id},
        .without_components = &.{frozen_id},
    });

    // Используем новый единый план API
    const plan = try buildPlan(&world, gpa);
    try attachPlan(&world, gpa, pipe, plan);
    try swapPlan(&world, gpa);
    // Устанавливаем dt для диспетчера
    const plan_ref = getPlan(&world, pipe) orelse {
        try std.testing.expect(false); // план должен существовать
        unreachable;
    };
    const dispatch = plan_ref.dispatch orelse {
        try std.testing.expect(false); // диспетчер должен существовать
        unreachable;
    };
    dispatch.dt = 0.5;

    var tm: threads.ThreadManager = .empty;
    try tm.init(gpa, io, 2);
    defer tm.deinit(gpa, io);

    const graph = plan_ref.graph;
    try tm.run(gpa, io, graph);

    try std.testing.expectEqual(@as(f32, 6.0), world.getComponent(Pos, e_moving, pos_id).?.x);
    try std.testing.expectEqual(@as(f32, 1.0), world.getComponent(Pos, e_frozen, pos_id).?.x);
    try std.testing.expectEqual(@as(f32, 1.0), world.getComponent(Pos, e_inactive, pos_id).?.x);

    deinitPlan(&world, gpa, pipe);
    try entity_system.destroySystem(&world, gpa, sys);
    try entity_system.destroyPhase(&world, gpa, phase);
    try entity_system.destroyPipeline(&world, gpa, pipe);
}



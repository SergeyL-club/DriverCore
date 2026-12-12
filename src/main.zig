const std = @import("std");
const sdk = @import("sdk");
const threads = @import("threads");
const entity_store = @import("entity_store");
const entity_link = @import("entity_link");
const entity_system = @import("entity_system");
const entity_pipeline = @import("entity_pipeline");
const entity_package = @import("entity_package");

const Allocator = std.mem.Allocator;

const World = entity_store.World;

const MAX_IMPORTS: usize = 32;
const MAX_EXPORTS: usize = 32;
const MAX_FRAME_DT: f32 = 0.1;

const AppControl = struct {
    pub const Self = @This();

    quit_requested: std.atomic.Value(bool) = .init(false),

    const vtable: sdk.AppApi.VTable = .{
        .requestQuit = requestQuit,
    };

    fn requestQuit(raw: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(raw.?));
        self.quit_requested.store(true, .release);
    }

    fn shouldQuit(self: *const Self) bool {
        return self.quit_requested.load(.acquire);
    }
};

fn detectWorkerCount() usize {
    const cpu_count = std.Thread.getCpuCount() catch return 1;
    if (cpu_count <= 1) return 0;
    return cpu_count - 1;
}

fn cleanupUnstarted(
    world: *World,
    gpa: Allocator,
    io: std.Io,
    loaded: []const sdk.EntityID,
    started: []const sdk.EntityID,
    builtins: []const entity_package.NamedService,
) void {
    var i = loaded.len;
    while (i != 0) {
        i -= 1;
        const candidate = loaded[i];
        if (containsEntity(started, candidate)) continue;
        entity_package.unloadDynPackage(world, gpa, io, candidate, builtins) catch {};
    }
}

fn containsEntity(list: []const sdk.EntityID, target: sdk.EntityID) bool {
    for (list) |item| {
        if (item.eql(target)) return true;
    }
    return false;
}

fn loadRequestWaves(
    world: *World,
    gpa: Allocator,
    io: std.Io,
    reqs: *entity_package.PackageRequests,
    loaded: *std.ArrayListUnmanaged(sdk.EntityID),
    builtins: []const entity_package.NamedService,
) ![]sdk.EntityID {
    var newly_loaded: std.ArrayListUnmanaged(sdk.EntityID) = .empty;
    errdefer newly_loaded.deinit(gpa);

    while (true) {
        const taken = try reqs.takeAll();
        defer entity_package.freeRequests(gpa, taken);
        if (taken.len == 0) break;

        var wave: std.ArrayListUnmanaged(sdk.EntityID) = .empty;
        defer wave.deinit(gpa);

        for (taken) |req| {
            if (req.kind != .load) {
                try reqs.push(req.kind, req.text);
                continue;
            }
            const pkg = try entity_package.loadDynPackage(world, gpa, io, req.text, 0, MAX_IMPORTS, MAX_EXPORTS);
            try wave.append(gpa, pkg);
            try newly_loaded.append(gpa, pkg);
        }
        if (wave.items.len == 0) break;
        const started_before = loaded.items.len;
        errdefer cleanupUnstarted(world, gpa, io, wave.items, loaded.items[started_before..], builtins);
        try entity_package.startPackagesOrdered(world, gpa, wave.items, builtins, loaded);
    }
    return newly_loaded.toOwnedSlice(gpa);
}

fn processReloadRequests(
    world: *World,
    gpa: Allocator,
    io: std.Io,
    pipe: sdk.EntityID,
    reqs: *entity_package.PackageRequests,
    builtins: []const entity_package.NamedService,
) !bool {
    const taken = try reqs.takeAll();
    defer entity_package.freeRequests(gpa, taken);
    if (taken.len == 0) return false;

    var prev_libs: std.ArrayListUnmanaged(entity_package.DynLibComp) = .empty;
    defer {
        for (prev_libs.items) |*prev| prev.deinit(gpa, io);
        prev_libs.deinit(gpa);
    }

    for (taken) |req| {
        if (req.kind != .reload) {
            try reqs.push(req.kind, req.text);
            continue;
        }
        const target = entity_package.findPackageByName(world, req.text) orelse continue;
        var prev = try entity_package.reloadDynPackageNext(world, gpa, io, target, builtins);
        prev_libs.append(gpa, prev) catch |err| {
            prev.deinit(gpa, io);
            return err;
        };

        try entity_package.refreshDependentImports(world, gpa, target, builtins);
        try entity_system.retireByOwner(world, target);
        try entity_pipeline.collectPackageSchedule(world, gpa, target);
    }
    if (prev_libs.items.len == 0) return false;

    try entity_pipeline.attachPlan(world, gpa, pipe, try entity_pipeline.buildPlan(world, gpa));
    try entity_pipeline.swapPlan(world, gpa);
    return true;
}

fn processUnloadRequests(
    world: *World,
    gpa: Allocator,
    io: std.Io,
    pipe: sdk.EntityID,
    reqs: *entity_package.PackageRequests,
    all_pkgs: *std.ArrayListUnmanaged(sdk.EntityID),
    builtins: []const entity_package.NamedService,
) !bool {
    const taken = try reqs.takeAll();
    defer entity_package.freeRequests(gpa, taken);
    if (taken.len == 0) return false;

    var retired: std.ArrayListUnmanaged(sdk.EntityID) = .empty;
    defer retired.deinit(gpa);

    for (taken) |req| {
        if (req.kind != .unload) {
            try reqs.push(req.kind, req.text);
            continue;
        }
        const target = entity_package.findPackageByName(world, req.text) orelse continue;
        if (entity_package.hasActiveDependent(world, target)) return error.PackageHasActiveDependent;

        try entity_system.retireByOwner(world, target);
        try retired.append(gpa, target);
    }
    if (retired.items.len == 0) return false;

    try entity_pipeline.attachPlan(world, gpa, pipe, try entity_pipeline.buildPlan(world, gpa));
    try entity_pipeline.swapPlan(world, gpa);

    for (retired.items) |target| {
        try entity_package.unloadDynPackage(world, gpa, io, target, builtins);
        removeEntity(all_pkgs, target);
    }
    return true;
}

fn removeEntity(list: *std.ArrayListUnmanaged(sdk.EntityID), target: sdk.EntityID) void {
    for (list.items, 0..) |item, i| {
        if (item.eql(target)) {
            _ = list.swapRemove(i);
            return;
        }
    }
}

/// Сегмент графа для последовательного выполнения.
const GraphSegment = struct {
    start_idx: usize,
    end_idx: usize, // exclusive
    /// dt для этого сегмента
    dt: f32,
    /// Количество итераций (1 для regular, fixed_steps для fixed)
    iterations: u32,
    /// true для fixed сегмента (нужен flush после каждой итерации)
    is_fixed: bool,
};

/// Контейнер для списка сегментов (возвращается по значению, избегает dangling pointer).
const SegmentList = struct {
    pub const Self = @This();
    items: [3]GraphSegment,
    len: usize,

    pub fn slice(self: *const Self) []const GraphSegment {
        return self.items[0..self.len];
    }
};

/// Определяет сегменты графа на основе метаданных узлов.
/// Узлы в graph.nodes уже отсортированы по фазам (order) благодаря pipeline_build.
/// Всегда создаёт 3 сегмента (Pre-fixed, Fixed, Post-fixed), если есть fixed-фазы,
/// даже когда fixed_steps == 0 (тогда Fixed сегмент просто пропускается).
fn buildGraphSegments(
    graph: *threads.Graph,
    node_meta: []const entity_pipeline.NodeMeta,
    fixed_dt: f32,
    fixed_steps: u32,
    frame_dt: f32,
) SegmentList {
    var seg_buf: [3]GraphSegment = undefined;
    var seg_count: usize = 0;

    // Находим диапазон индексов fixed-узлов
    var fixed_start: usize = graph.nodes.len;
    var fixed_end: usize = 0;
    var has_fixed: bool = false;

    for (node_meta, 0..) |meta, idx| {
        if (meta.is_fixed) {
            has_fixed = true;
            fixed_start = @min(fixed_start, idx);
            fixed_end = @max(fixed_end, idx + 1);
        }
    }

    if (has_fixed) {
        // 1. Pre-fixed сегмент (узлы до fixed_start, не fixed)
        if (fixed_start > 0) {
            seg_buf[seg_count] = .{
                .start_idx = 0,
                .end_idx = fixed_start,
                .dt = frame_dt,
                .iterations = 1,
                .is_fixed = false,
            };
            seg_count += 1;
        }

        // 2. Fixed сегмент — всегда создаём, iterations = fixed_steps (может быть 0)
        seg_buf[seg_count] = .{
            .start_idx = fixed_start,
            .end_idx = fixed_end,
            .dt = fixed_dt,
            .iterations = fixed_steps,
            .is_fixed = true,
        };
        seg_count += 1;

        // 3. Post-fixed сегмент (узлы после fixed_end, не fixed)
        if (fixed_end < graph.nodes.len) {
            seg_buf[seg_count] = .{
                .start_idx = fixed_end,
                .end_idx = graph.nodes.len,
                .dt = frame_dt,
                .iterations = 1,
                .is_fixed = false,
            };
            seg_count += 1;
        }
    } else {
        // Нет fixed-фаз — выполняем весь граф как один regular сегмент
        seg_buf[seg_count] = .{
            .start_idx = 0,
            .end_idx = graph.nodes.len,
            .dt = frame_dt,
            .iterations = 1,
            .is_fixed = false,
        };
        seg_count += 1;
    }

    return .{ .items = seg_buf, .len = seg_count };
}

/// Вычисляет in-degree узла только внутри заданного сегмента.
fn computeSegmentInDegree(graph: *threads.Graph, node_idx: usize, seg_start: usize, seg_end: usize) u32 {
    var count: u32 = 0;
    const node = graph.nodes[node_idx];
    for (graph.edge_targets[node.edge_start..node.edge_end]) |target_idx| {
        // Считаем только ребра к узлам внутри этого же сегмента
        if (target_idx >= seg_start and target_idx < seg_end) {
            count += 1;
        }
    }
    return count;
}

/// Запускает один сегмент графа.
fn runGraphSegment(
    gpa: Allocator,
    io: std.Io,
    tm: *threads.ThreadManager,
    graph: *threads.Graph,
    dispatch: *entity_pipeline.QueryDispatch,
    seg: GraphSegment,
) !void {
    // Сбрасываем состояние графа перед каждым сегментом
    graph.resetRunState();

    // Подготавливаем scratch для ThreadManager
    const total_workers = tm.threads.len + 1;
    const word_count = (graph.nodes.len + 63) / 64;
    try tm.scratchPtr().ensure(gpa, total_workers, word_count);

    var active: threads.ActiveRun = .{
        .graph = graph,
        .any = tm.scratch.any,
        .main = tm.scratch.main,
        .fixed = tm.scratch.fixed,
        .remaining_nodes = .init(@intCast(seg.end_idx - seg.start_idx)),
        .entered_workers = .init(0),
        .active_workers = .init(0),
    };

    // Устанавливаем dt для диспетчера (dispatch гарантированно не null в месте вызова)
    dispatch.dt = seg.dt;

    // Активируем только узлы сегмента, у которых нет зависимостей ВНУТРИ сегмента
    for (seg.start_idx..seg.end_idx) |idx| {
        const seg_in_degree = computeSegmentInDegree(graph, idx, seg.start_idx, seg.end_idx);
        if (seg_in_degree == 0) {
            threads.activateNode(&active, @intCast(idx));
        }
    }

    const expected: u32 = @intCast(tm.threads.len);
    active.active_workers.store(expected, .release);

    tm.wake_mutex.lockUncancelable(io);
    tm.active_run = &active;
    tm.generation +%= 1;
    tm.wake_cond.broadcast(io);
    tm.wake_mutex.unlock(io);

    while (active.remaining_nodes.load(.acquire) > 0) {
        if (!threads.stepWorker(&active, 0)) {
            std.Thread.yield() catch {};
        }
    }

    while (active.entered_workers.load(.acquire) != expected or
        active.active_workers.load(.acquire) != 0)
    {
        std.Thread.yield() catch {};
    }

    tm.wake_mutex.lockUncancelable(io);
    tm.active_run = null;
    tm.wake_mutex.unlock(io);
}

/// Запускает граф с соблюдением порядка фаз (order):
/// 1. pre-fixed фазы (order < fixed) — 1 раз с frame_dt
/// 2. fixed фазы — fixed_steps раз с fixed_dt (flush после каждого шага)
/// 3. post-fixed фазы (order > fixed) — 1 раз с frame_dt
fn runGraphWithFixedSteps(
    gpa: Allocator,
    io: std.Io,
    tm: *threads.ThreadManager,
    graph: *threads.Graph,
    dispatch: *entity_pipeline.QueryDispatch,
    node_meta: []const entity_pipeline.NodeMeta,
    fixed_dt: f32,
    fixed_steps: u32,
    frame_dt: f32,
) !void {
    const segments = buildGraphSegments(graph, node_meta, fixed_dt, fixed_steps, frame_dt);

    for (segments) |seg| {
        var iter: u32 = 0;
        while (iter < seg.iterations) : (iter += 1) {
            try runGraphSegment(gpa, io, tm, graph, dispatch, seg);
            // flush после каждой итерации fixed сегмента будет в главном цикле
        }
    }
}

/// Запускает корневой пакет, его `requires` и крутит кадры до `app.quit()`.
pub fn runHost(gpa: Allocator, io: std.Io, entry_dll: []const u8) !void {
    var gpa_mut = gpa;
    const alloc_api: sdk.AllocatorApi = .fromPtr(&gpa_mut);

    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer {
        entity_link.deinitRules(&world, gpa);
        world.deinit(gpa);
    }

    const reqs = try entity_package.ensureRequests(&world, gpa);
    defer entity_package.deinitRequests(&world);
    const pkg_api = reqs.asApi();

    var cmds: entity_store.WorldCommands = .init(gpa, io);
    defer cmds.deinit();
    const cmd_api = cmds.asApi();

    var world_res: entity_store.WorldResources = .init(gpa, io, &world, &cmds);
    const res_api = world_res.asApi();

    var app: AppControl = .{};

    const builtins = [_]entity_package.NamedService{
        .{
            .name = "allocator",
            .handle = .{ .ctx = alloc_api.ctx, .vtable = alloc_api.vtable },
        },
        .{
            .name = "packages",
            .handle = .{ .ctx = pkg_api.ctx, .vtable = pkg_api.vtable },
        },
        .{
            .name = "commands",
            .handle = .{ .ctx = cmd_api.ctx, .vtable = cmd_api.vtable },
        },
        .{
            .name = "resources",
            .handle = .{ .ctx = res_api.ctx, .vtable = res_api.vtable },
        },
        .{
            .name = "app",
            .handle = .{ .ctx = &app, .vtable = &AppControl.vtable },
        },
    };
    var all_pkgs: std.ArrayListUnmanaged(sdk.EntityID) = .empty;
    defer {
        var i = all_pkgs.items.len;
        while (i != 0) {
            i -= 1;
            entity_package.unloadDynPackage(&world, gpa, io, all_pkgs.items[i], &builtins) catch {};
        }
        all_pkgs.deinit(gpa);
    }

    var initial_loaded: std.ArrayListUnmanaged(sdk.EntityID) = .empty;
    defer initial_loaded.deinit(gpa);

    _ = try entity_package.loadDynPackageGraph(
        &world,
        gpa,
        io,
        entry_dll,
        0,
        MAX_IMPORTS,
        MAX_EXPORTS,
        &initial_loaded,
    );
    const started_before = all_pkgs.items.len;
    errdefer cleanupUnstarted(&world, gpa, io, initial_loaded.items, all_pkgs.items[started_before..], &builtins);
    try entity_package.startPackagesOrdered(&world, gpa, initial_loaded.items, &builtins, &all_pkgs);

    const pipe = try entity_system.createPipeline(&world, gpa, "frame");
    defer {
        entity_pipeline.deinitPlan(&world, gpa, pipe);
        entity_system.destroyPipeline(&world, gpa, pipe) catch {};
    }

    for (all_pkgs.items) |pkg_ent| {
        try entity_pipeline.collectPackageSchedule(&world, gpa, pkg_ent);
    }

    // Строим единый план
    const plan = try entity_pipeline.buildPlan(&world, gpa);
    try entity_pipeline.attachPlan(&world, gpa, pipe, plan);
    try entity_pipeline.swapPlan(&world, gpa);

    var tm: threads.ThreadManager = .empty;
    try tm.init(gpa, io, detectWorkerCount());
    defer tm.deinit(gpa, io);

    // Получаем план (граф, диспетчер, метаданные узлов)
    const initial_plan = entity_pipeline.getPlan(&world, pipe) orelse {
        return error.PipelineNotInitialized;
    };
    var graph = initial_plan.graph;
    var dispatch = initial_plan.dispatch;
    var node_meta = initial_plan.node_meta;

    // Находим fixed_dt из метаданных (берём первую fixed фазу)
    var fixed_dt: f32 = 1.0 / 60.0;
    for (node_meta) |meta| {
        if (meta.is_fixed and meta.fixed_hz > 0) {
            fixed_dt = 1.0 / meta.fixed_hz;
            break;
        }
    }

    var prev_time = std.Io.Clock.awake.now(io);
    // Аккумулятор для фиксированного таймстепа
    var fixed_accumulator: f32 = 0;
    // Защита от "спирали смерти" - макс 250мс за кадр
    const MAX_ACCUM_DT: f32 = 0.25;

    while (!app.shouldQuit()) {
        const now = std.Io.Clock.awake.now(io);
        const raw_dt: f32 = @floatCast(@as(f64, @floatFromInt(prev_time.durationTo(now).toNanoseconds())) / 1e9);
        prev_time = now;
        // Ограничиваем dt для защиты от спирали смерти
        const frame_dt = @min(@max(raw_dt, 0.0), MAX_FRAME_DT);

        // Накапливаем время для fixed timestep
        fixed_accumulator += @min(frame_dt, MAX_ACCUM_DT);

        // Вычисляем количество fixed шагов в этом кадре
        const fixed_steps: u32 = @intFromFloat(fixed_accumulator / fixed_dt);
        if (fixed_steps > 0) {
            fixed_accumulator -= @as(f32, @floatFromInt(fixed_steps)) * fixed_dt;
        }

        // Строим сегменты один раз за кадр (граф не меняется внутри кадра)
        const seg_list = buildGraphSegments(graph, node_meta, fixed_dt, fixed_steps, frame_dt);
        const segments = seg_list.slice();

        // Запускаем сегменты последовательно
        if (dispatch) |d| {
            for (segments) |seg| {
                var iter: u32 = 0;
                while (iter < seg.iterations) : (iter += 1) {
                    d.dt = seg.dt;
                    try runGraphSegment(gpa, io, &tm, graph, d, seg);
                    // После каждой итерации fixed сегмента - flush команд
                    if (seg.is_fixed) {
                        _ = try cmds.flush(&world);
                    }
                }
            }
        } else {
            // Fallback если диспетчера нет - запускаем весь граф
            try tm.run(gpa, io, graph);
        }

        // Финальный флаш команд после всех фаз
        const flushed = try cmds.flush(&world);
        try entity_link.cleanupDeadTargets(&world, gpa);

        var rebuilt = false;
        const late_deps = try loadRequestWaves(&world, gpa, io, reqs, &all_pkgs, &builtins);
        defer gpa.free(late_deps);
        if (late_deps.len != 0) {
            try entity_package.refreshOptionalImports(&world, gpa, &builtins);
            for (late_deps) |pkg_ent| {
                try entity_pipeline.collectPackageSchedule(&world, gpa, pkg_ent);
            }
            rebuilt = true;
        }

        var plan_changed = false;

        if (try processReloadRequests(&world, gpa, io, pipe, reqs, &builtins)) {
            plan_changed = true;
        }
        if (try processUnloadRequests(&world, gpa, io, pipe, reqs, &all_pkgs, &builtins)) {
            plan_changed = true;
        }
        if (rebuilt or plan_changed or (flushed and try entity_pipeline.refreshDispatchPages(&world, gpa, pipe))) {
            const new_plan = try entity_pipeline.buildPlan(&world, gpa);
            try entity_pipeline.attachPlan(&world, gpa, pipe, new_plan);
            try entity_pipeline.swapPlan(&world, gpa);
            // Обновляем указатели
            const updated_plan = entity_pipeline.getPlan(&world, pipe);
            if (updated_plan) |p| {
                graph = p.graph;
                dispatch = p.dispatch;
                node_meta = p.node_meta;
                // Обновляем fixed_dt
                for (node_meta) |meta| {
                    if (meta.is_fixed and meta.fixed_hz > 0) {
                        fixed_dt = 1.0 / meta.fixed_hz;
                        break;
                    }
                }
            }
        }
    }

    for (all_pkgs.items) |pkg_ent| {
        try entity_system.retireByOwner(&world, pkg_ent);
    }
    try entity_pipeline.swapPlan(&world, gpa);
}

/// Точка входа хоста DriverCore. Берёт путь к корневой DLL из CLI-аргумента или `-Dentry=...`.
pub fn main(init: std.process.Init) !void {
    const build_options = @import("build_options");

    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();

    _ = args.next();
    const entry_dll = args.next() orelse build_options.entry orelse {
        std.log.err("missing entry package path: pass <path.dll> as CLI argument or build with -Dentry=<path.dll>", .{});
        return error.MissingEntryPackage;
    };
    try runHost(init.gpa, init.io, entry_dll);
}

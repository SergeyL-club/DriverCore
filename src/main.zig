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

    try entity_pipeline.attachPlan(&world, gpa, pipe, try entity_pipeline.buildPlan(&world, gpa));
    try entity_pipeline.swapPlan(&world, gpa);

    var tm: threads.ThreadManager = .empty;
    try tm.init(gpa, io, detectWorkerCount());
    defer tm.deinit(gpa, io);

    const graph_id = world.registry.getIdByName(@typeName(threads.Graph)).?;
    var graph = world.getComponent(threads.Graph, pipe, graph_id).?;
    var prev_time = std.Io.Clock.awake.now(io);

    while (!app.shouldQuit()) {
        const now = std.Io.Clock.awake.now(io);
        const raw_dt: f32 = @floatCast(@as(f64, @floatFromInt(prev_time.durationTo(now).toNanoseconds())) / 1e9);
        prev_time = now;
        entity_pipeline.setDispatchDt(&world, pipe, @min(@max(raw_dt, 0.0), MAX_FRAME_DT));

        try tm.run(gpa, io, graph);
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

        if (try processReloadRequests(&world, gpa, io, pipe, reqs, &builtins)) {
            graph = world.getComponent(threads.Graph, pipe, graph_id).?;
        }
        if (try processUnloadRequests(&world, gpa, io, pipe, reqs, &all_pkgs, &builtins)) {
            graph = world.getComponent(threads.Graph, pipe, graph_id).?;
        }
        if (rebuilt or (flushed and try entity_pipeline.refreshDispatchPages(&world, gpa, pipe))) {
            try entity_pipeline.attachPlan(&world, gpa, pipe, try entity_pipeline.buildPlan(&world, gpa));
            try entity_pipeline.swapPlan(&world, gpa);
            graph = world.getComponent(threads.Graph, pipe, graph_id).?;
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

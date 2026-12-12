const std = @import("std");
const mod = @import("root.zig");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Atomic = std.atomic.Value;
const Io = std.Io;
const Thread = std.Thread;

const Graph = mod.Graph;

const PRIORITY_COUNT: usize = 4;

const MaskBucket = struct {
    words: []Atomic(u64),
};

const LaneMasks = struct {
    pub const Self = @This();

    buckets: [PRIORITY_COUNT]MaskBucket align(64),

    pub const empty: Self = .{
        .buckets = [_]MaskBucket{.{ .words = &.{} }} ** PRIORITY_COUNT,
    };
};

/// Контекст запуска графа (публично для кастомных раннеров).
pub const ActiveRun = struct {
    graph: *Graph,
    any: LaneMasks,
    main: LaneMasks,
    fixed: []LaneMasks,
    remaining_nodes: Atomic(u32),
    entered_workers: Atomic(u32),
    active_workers: Atomic(u32),
};

const RunScratch = struct {
    pub const Self = @This();

    any: LaneMasks,
    main: LaneMasks,
    fixed: []LaneMasks,
    word_cap: usize,

    pub const empty: Self = .{
        .any = .empty,
        .main = .empty,
        .fixed = &.{},
        .word_cap = 0,
    };

    fn deinit(self: *Self, gpa: Allocator) void {
        deinitLaneMasks(gpa, &self.any);
        deinitLaneMasks(gpa, &self.main);
        for (self.fixed) |*lane| deinitLaneMasks(gpa, lane);
        if (self.fixed.len != 0) gpa.free(self.fixed);
        self.* = .empty;
    }

    /// Гарантирует, что scratch буферы достаточно велики (публично для кастомных раннеров).
pub fn ensure(self: *Self, gpa: Allocator, total_workers: usize, word_count: usize) Allocator.Error!void {
        if (self.word_cap < word_count or self.fixed.len != total_workers) {
            self.deinit(gpa);
            self.any = try initLaneMasks(gpa, word_count);
            self.main = try initLaneMasks(gpa, word_count);
            self.fixed = try gpa.alloc(LaneMasks, total_workers);
            for (self.fixed) |*lane| lane.* = .empty;
            for (self.fixed) |*lane| lane.* = try initLaneMasks(gpa, word_count);
            self.word_cap = word_count;
        }
        clearLaneMasks(&self.any, word_count);
        clearLaneMasks(&self.main, word_count);
        for (self.fixed) |*lane| clearLaneMasks(lane, word_count);
    }
};

fn clearLaneMasks(lane: *LaneMasks, word_count: usize) void {
    for (&lane.buckets) |bucket| {
        for (bucket.words[0..word_count]) |*word| {
            word.store(0, .monotonic);
        }
    }
}

/// Исполнитель статического DAG с привязкой к потокам.
pub const ThreadManager = struct {
    pub const Self = @This();

    /// Ошибки запуска пула потоков.
    pub const ErrorInit = Allocator.Error || Thread.SpawnError;

    /// Ошибки прогона графа.
    pub const ErrorRun = Allocator.Error || error{InvalidAffinity};

    /// Общий набор ошибок `ThreadManager`.
    pub const Error = ErrorInit || ErrorRun;

    threads: []Thread,
    wake_mutex: Io.Mutex,
    wake_cond: Io.Condition,
    active_run: ?*ActiveRun,
    generation: u64,
    stopping: bool,
    scratch: RunScratch,

    /// Возвращает ссылку на scratch буфер для кастомных раннеров.
    pub fn scratchPtr(self: *Self) *RunScratch {
        return &self.scratch;
    }

    /// Пустой неинициализированный менеджер потоков.
    pub const empty: Self = .{
        .threads = &.{},
        .wake_mutex = .init,
        .wake_cond = .init,
        .active_run = null,
        .generation = 0,
        .stopping = false,
        .scratch = .empty,
    };

    /// Запускает `worker_count` доп. потоков (`0` — главный).
    pub fn init(self: *Self, gpa: Allocator, io: Io, worker_count: usize) ErrorInit!void {
        self.* = .empty;
        if (worker_count == 0) return;

        const threads = try gpa.alloc(Thread, worker_count);
        errdefer gpa.free(threads);
        self.threads = threads;

        var spawned: usize = 0;
        errdefer {
            self.wake_mutex.lockUncancelable(io);
            self.stopping = true;
            self.wake_cond.broadcast(io);
            self.wake_mutex.unlock(io);
            for (self.threads[0..spawned]) |t| t.join();
            self.* = .empty;
        }

        while (spawned < worker_count) : (spawned += 1) {
            const worker_index: u32 = @intCast(spawned + 1);
            self.threads[spawned] = try Thread.spawn(.{}, workerMain, .{ self, io, worker_index });
        }
    }

    /// Останавливает воркеры с пробуждением и чистит пул.
    pub fn deinit(self: *Self, gpa: Allocator, io: Io) void {
        if (self.threads.len > 0) {
            self.wake_mutex.lockUncancelable(io);
            self.stopping = true;
            self.wake_cond.broadcast(io);
            self.wake_mutex.unlock(io);

            for (self.threads) |t| t.join();
            gpa.free(self.threads);
        }
        self.scratch.deinit(gpa);
        self.* = .empty;
    }

    /// Синхронно прогоняет `graph` (вызывающий поток — `0`).
    pub fn run(self: *Self, gpa: Allocator, io: Io, graph: *Graph) ErrorRun!void {
        const total_workers = self.threads.len + 1;
        for (graph.nodes) |node| {
            if (node.affinity == .fixed_worker and node.worker_index >= total_workers) {
                return error.InvalidAffinity;
            }
        }

        graph.resetRunState();

        const word_count = (graph.nodes.len + 63) / 64;
        try self.scratch.ensure(gpa, total_workers, word_count);

        var active: ActiveRun = .{
            .graph = graph,
            .any = self.scratch.any,
            .main = self.scratch.main,
            .fixed = self.scratch.fixed,
            .remaining_nodes = .init(@intCast(graph.nodes.len)),
            .entered_workers = .init(0),
            .active_workers = .init(0),
        };

        for (graph.nodes, 0..) |node, idx| {
            if (node.in_degree == 0) {
                activateNode(&active, @intCast(idx));
            }
        }

        const expected: u32 = @intCast(self.threads.len);
        active.active_workers.store(expected, .release);

        self.wake_mutex.lockUncancelable(io);
        self.active_run = &active;
        self.generation +%= 1;
        self.wake_cond.broadcast(io);
        self.wake_mutex.unlock(io);

        while (active.remaining_nodes.load(.acquire) > 0) {
            if (!stepWorker(&active, 0)) {
                Thread.yield() catch {};
            }
        }

        while (active.entered_workers.load(.acquire) != expected or
            active.active_workers.load(.acquire) != 0)
        {
            Thread.yield() catch {};
        }

        self.wake_mutex.lockUncancelable(io);
        self.active_run = null;
        self.wake_mutex.unlock(io);
    }

    fn workerMain(self: *Self, io: Io, worker_index: u32) void {
        var seen_gen: u64 = 0;

        while (true) {
            self.wake_mutex.lockUncancelable(io);
            while (!self.stopping and (self.active_run == null or self.generation == seen_gen)) {
                self.wake_cond.waitUncancelable(io, &self.wake_mutex);
            }
            if (self.stopping) {
                self.wake_mutex.unlock(io);
                return;
            }
            const active = self.active_run.?;
            seen_gen = self.generation;
            _ = active.entered_workers.fetchAdd(1, .acq_rel);
            self.wake_mutex.unlock(io);

            while (active.remaining_nodes.load(.acquire) > 0) {
                if (!stepWorker(active, worker_index)) {
                    Thread.yield() catch {};
                }
            }
            _ = active.active_workers.fetchSub(1, .acq_rel);
        }
    }
};

fn initLaneMasks(gpa: Allocator, word_count: usize) Allocator.Error!LaneMasks {
    var lane: LaneMasks = .{ .buckets = undefined };
    var i: usize = 0;
    errdefer {
        var j: usize = 0;
        while (j < i) : (j += 1) gpa.free(lane.buckets[j].words);
    }

    while (i < PRIORITY_COUNT) : (i += 1) {
        const words = try gpa.alloc(Atomic(u64), word_count);
        for (words) |*w| w.* = .init(0);
        lane.buckets[i] = .{ .words = words };
    }
    return lane;
}

fn deinitLaneMasks(gpa: Allocator, lane: *LaneMasks) void {
    for (&lane.buckets) |*b| {
        if (b.words.len > 0) gpa.free(b.words);
        b.words = &.{};
    }
}

fn laneForNode(active: *ActiveRun, node_idx: u32) *LaneMasks {
    const node = active.graph.nodes[node_idx];
    return switch (node.affinity) {
        .any => &active.any,
        .main_thread => &active.main,
        .fixed_worker => &active.fixed[node.worker_index],
    };
}

fn setReadyBit(lane: *LaneMasks, prio: usize, node_idx: u32) void {
    const word_idx = node_idx / 64;
    const bit: u64 = @as(u64, 1) << @intCast(node_idx % 64);
    _ = lane.buckets[prio].words[word_idx].fetchOr(bit, .release);
}

fn clearReadyBit(lane: *LaneMasks, prio: usize, node_idx: u32) void {
    const word_idx = node_idx / 64;
    const bit: u64 = @as(u64, 1) << @intCast(node_idx % 64);
    _ = lane.buckets[prio].words[word_idx].fetchAnd(~bit, .release);
}

/// Активирует узел для исполнения (публично для кастомных раннеров).
pub fn activateNode(active: *ActiveRun, node_idx: u32) void {
    const node = active.graph.nodes[node_idx];
    if (node.chunk_count == 0) {
        finishNode(active, node_idx);
        return;
    }
    setReadyBit(laneForNode(active, node_idx), @intFromEnum(node.priority), node_idx);
}

/// Завершает узел и разблокирует следующие (публично для кастомных раннеров).
pub fn finishNode(active: *ActiveRun, node_idx: u32) void {
    const graph = active.graph;
    const node = graph.nodes[node_idx];

    for (graph.edge_targets[node.edge_start..node.edge_end]) |target_idx| {
        const prev = graph.states[target_idx].remaining_deps.fetchSub(1, .acq_rel);
        assert(prev > 0);
        if (prev == 1) {
            activateNode(active, target_idx);
        }
    }

    const left = active.remaining_nodes.fetchSub(1, .acq_rel);
    assert(left > 0);
}

/// Выполняет один чанк работы (публично для кастомных раннеров).
pub fn stepWorker(active: *ActiveRun, worker_index: u32) bool {
    if (worker_index == 0) {
        if (tryPickFromLane(active, &active.main, 0)) |node_idx| {
            runNodeChunk(active, node_idx, 0);
            return true;
        }
    }

    if (tryPickFromLane(active, &active.fixed[worker_index], worker_index)) |node_idx| {
        runNodeChunk(active, node_idx, worker_index);
        return true;
    }

    if (tryPickFromLane(active, &active.any, worker_index)) |node_idx| {
        runNodeChunk(active, node_idx, worker_index);
        return true;
    }

    return false;
}

fn tryPickFromLane(active: *ActiveRun, lane: *LaneMasks, worker_index: u32) ?u32 {
    const n: usize = active.graph.nodes.len;
    if (n == 0) return null;

    var prio: usize = 0;
    while (prio < PRIORITY_COUNT) : (prio += 1) {
        const words = lane.buckets[prio].words;
        const word_count = words.len;
        const start_word = (worker_index * 7) % word_count;

        var offset: usize = 0;
        while (offset < word_count) : (offset += 1) {
            const w_idx = (start_word + offset) % word_count;
            const bits = words[w_idx].load(.monotonic);
            if (bits == 0) continue;

            const start_bit: u6 = @intCast((worker_index * 13) % 64);
            if (findSetFrom(bits, start_bit)) |bit_idx| {
                const node_idx: u32 = @intCast(w_idx * 64 + bit_idx);
                if (node_idx < n) return node_idx;
            }
        }
    }
    return null;
}

fn findSetFrom(bits: u64, start_bit: u6) ?usize {
    const upper_mask: u64 = (~@as(u64, 0)) << start_bit;
    const upper = bits & upper_mask;
    if (upper != 0) return @ctz(upper);
    if (bits != 0) return @ctz(bits);
    return null;
}

fn runNodeChunk(active: *ActiveRun, node_idx: u32, worker_index: u32) void {
    const node = active.graph.nodes[node_idx];
    const st = &active.graph.states[node_idx];

    const begin = st.next_item.fetchAdd(node.grain, .monotonic);
    if (begin >= node.item_count) {
        clearReadyBit(laneForNode(active, node_idx), @intFromEnum(node.priority), node_idx);
        return;
    }

    const end = @min(begin + node.grain, node.item_count);
    if (end >= node.item_count) {
        clearReadyBit(laneForNode(active, node_idx), @intFromEnum(node.priority), node_idx);
    }

    const func = node.func.?;
    var item = begin;
    while (item < end) : (item += 1) {
        func(worker_index, item, node.ctx);
    }

    const prev_chunks = st.remaining_chunks.fetchSub(1, .acq_rel);
    assert(prev_chunks > 0);
    if (prev_chunks == 1) {
        finishNode(active, node_idx);
    }
}

test "ThreadManager: runs items once across 0, 1, and 4 workers" {
    const Ctx = struct {
        hits: [37]Atomic(u32) = [_]Atomic(u32){.init(0)} ** 37,
        max_worker: Atomic(u32) = .init(0),

        fn runItem(worker_index: u32, item_index: u32, raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.hits[item_index].fetchAdd(1, .monotonic);
            _ = self.max_worker.fetchMax(worker_index, .monotonic);
        }
    };

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const worker_counts = [_]usize{ 0, 1, 4 };

    for (worker_counts) |wc| {
        var tm: ThreadManager = .empty;
        try tm.init(gpa, io, wc);
        defer tm.deinit(gpa, io);

        var ctx: Ctx = .{};
        const nodes = [_]mod.NodeDesc{.{
            .func = Ctx.runItem,
            .ctx = &ctx,
            .item_count = 37,
            .grain = 5,
            .priority = .normal,
            .affinity = .any,
            .worker_index = 0,
        }};

        var graph = try Graph.compile(gpa, .{
            .nodes = &nodes,
            .node_count = nodes.len,
            .edges = &.{},
            .edge_count = 0,
        });
        defer graph.deinit(gpa);

        try tm.run(gpa, io, &graph);

        for (ctx.hits) |hit| {
            try std.testing.expectEqual(@as(u32, 1), hit.load(.acquire));
        }
        try std.testing.expect(ctx.max_worker.load(.acquire) <= wc);
    }
}

test "ThreadManager: edge order beats priority across barrier" {
    const Ctx = struct {
        step: Atomic(u32) = .init(0),
        first_seen: Atomic(u32) = .init(99),
        last_seen: Atomic(u32) = .init(99),

        fn first(_: u32, _: u32, raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const s = self.step.fetchAdd(1, .acq_rel);
            self.first_seen.store(s, .release);
        }

        fn last(_: u32, _: u32, raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const s = self.step.fetchAdd(1, .acq_rel);
            self.last_seen.store(s, .release);
        }
    };

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tm: ThreadManager = .empty;
    try tm.init(gpa, io, 4);
    defer tm.deinit(gpa, io);

    var ctx: Ctx = .{};
    const nodes = [_]mod.NodeDesc{
        .{ .func = Ctx.first, .ctx = &ctx, .item_count = 1, .grain = 1, .priority = .low, .affinity = .any, .worker_index = 0 },
        .{ .func = null, .ctx = null, .item_count = 0, .grain = 0, .priority = .normal, .affinity = .any, .worker_index = 0 },
        .{ .func = Ctx.last, .ctx = &ctx, .item_count = 1, .grain = 1, .priority = .critical, .affinity = .any, .worker_index = 0 },
    };
    const edges = [_]mod.Edge{
        .{ .before = 0, .after = 1 },
        .{ .before = 1, .after = 2 },
    };

    var graph = try Graph.compile(gpa, .{
        .nodes = &nodes,
        .node_count = nodes.len,
        .edges = &edges,
        .edge_count = edges.len,
    });
    defer graph.deinit(gpa);

    try tm.run(gpa, io, &graph);
    try std.testing.expectEqual(@as(u32, 0), ctx.first_seen.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), ctx.last_seen.load(.acquire));
}

test "ThreadManager: respects main_thread, fixed_worker, and rejects bad affinity" {
    const Ctx = struct {
        main_worker: Atomic(u32) = .init(99),
        fixed_worker: Atomic(u32) = .init(99),

        fn recordMain(worker_index: u32, _: u32, raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.main_worker.store(worker_index, .release);
        }

        fn recordFixed(worker_index: u32, _: u32, raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.fixed_worker.store(worker_index, .release);
        }
    };

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tm: ThreadManager = .empty;
    try tm.init(gpa, io, 2);
    defer tm.deinit(gpa, io);

    var ctx: Ctx = .{};
    const nodes = [_]mod.NodeDesc{
        .{ .func = Ctx.recordMain, .ctx = &ctx, .item_count = 1, .grain = 1, .priority = .normal, .affinity = .main_thread, .worker_index = 0 },
        .{ .func = Ctx.recordFixed, .ctx = &ctx, .item_count = 1, .grain = 1, .priority = .normal, .affinity = .fixed_worker, .worker_index = 2 },
    };

    var graph = try Graph.compile(gpa, .{
        .nodes = &nodes,
        .node_count = nodes.len,
        .edges = &.{},
        .edge_count = 0,
    });
    defer graph.deinit(gpa);

    try tm.run(gpa, io, &graph);
    try std.testing.expectEqual(@as(u32, 0), ctx.main_worker.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), ctx.fixed_worker.load(.acquire));

    const invalid_nodes = [_]mod.NodeDesc{
        .{ .func = Ctx.recordFixed, .ctx = &ctx, .item_count = 1, .grain = 1, .priority = .normal, .affinity = .fixed_worker, .worker_index = 3 },
    };
    var bad_graph = try Graph.compile(gpa, .{
        .nodes = &invalid_nodes,
        .node_count = invalid_nodes.len,
        .edges = &.{},
        .edge_count = 0,
    });
    defer bad_graph.deinit(gpa);

    try std.testing.expectError(error.InvalidAffinity, tm.run(gpa, io, &bad_graph));
}

test "ThreadManager: repeated run performs zero allocations" {
    const Ctx = struct {
        hits: Atomic(u32) = .init(0),

        fn step(_: u32, _: u32, raw: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.hits.fetchAdd(1, .monotonic);
        }
    };

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tm: ThreadManager = .empty;
    try tm.init(gpa, io, 2);
    defer tm.deinit(gpa, io);

    var ctx: Ctx = .{};
    const nodes = [_]mod.NodeDesc{.{
        .func = Ctx.step,
        .ctx = &ctx,
        .item_count = 8,
        .grain = 2,
        .priority = .normal,
        .affinity = .any,
        .worker_index = 0,
    }};

    var graph = try Graph.compile(gpa, .{
        .nodes = &nodes,
        .node_count = nodes.len,
        .edges = &.{},
        .edge_count = 0,
    });
    defer graph.deinit(gpa);

    try tm.run(gpa, io, &graph);

    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try tm.run(failing.allocator(), io, &graph);
    try tm.run(failing.allocator(), io, &graph);

    try std.testing.expectEqual(@as(u32, 24), ctx.hits.load(.acquire));
}

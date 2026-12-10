const std = @import("std");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Atomic = std.atomic.Value;

/// Приоритет выбора уже готового узла (не нарушает рёбра).
pub const Priority = enum(u8) {
    critical = 0,
    high = 1,
    normal = 2,
    low = 3,
};

/// Привязка исполнения узла к потоку.
pub const Affinity = enum(u8) {
    any = 0,
    main_thread = 1,
    fixed_worker = 2,
};

/// C-ABI функция исполнения диапазона элементов узла.
pub const TaskFn = *const fn (worker_index: u32, item_index: u32, ctx: ?*anyopaque) callconv(.c) void;

/// C-ABI описание узла графа (`func == null` — пустой барьер).
pub const NodeDesc = extern struct {
    func: ?TaskFn,
    ctx: ?*anyopaque,
    item_count: u32,
    grain: u32,
    priority: Priority,
    affinity: Affinity,
    worker_index: u16,
};

/// C-ABI направленное ребро `before -> after`.
pub const Edge = extern struct {
    before: u32,
    after: u32,
};

/// C-ABI входное описание статического DAG.
pub const GraphDesc = extern struct {
    nodes: [*]const NodeDesc,
    node_count: u32,
    edges: [*]const Edge,
    edge_count: u32,
};

/// Скомпилированный узел внутри `Graph`.
pub const CompiledNode = struct {
    func: ?TaskFn,
    ctx: ?*anyopaque,
    item_count: u32,
    grain: u32,
    chunk_count: u32,
    in_degree: u32,
    edge_start: u32,
    edge_end: u32,
    priority: Priority,
    affinity: Affinity,
    worker_index: u16,
};

/// Живое состояние прогона одного узла.
pub const NodeState = struct {
    remaining_deps: Atomic(u32),
    next_item: Atomic(u32),
    remaining_chunks: Atomic(u32),
};

/// Скомпилированный DAG без self-pointer'ов (безопасен при переезде).
pub const Graph = struct {
    pub const Self = @This();

    /// Ошибки компиляции графа.
    pub const ErrorCompile = Allocator.Error || error{
        EmptyGraph,
        InvalidEdge,
        CyclicDependency,
        InvalidGrain,
    };

    /// Общий набор ошибок `Graph`.
    pub const Error = ErrorCompile;

    nodes: []CompiledNode,
    edge_targets: []u32,
    states: []NodeState,

    /// Пустой неинициализированный граф.
    pub const empty: Self = .{
        .nodes = &.{},
        .edge_targets = &.{},
        .states = &.{},
    };

    /// Проверяет DAG, убирает дубли рёбер и строит CSR-граф.
    pub fn compile(gpa: Allocator, desc: GraphDesc) ErrorCompile!Self {
        if (desc.node_count == 0) return error.EmptyGraph;

        const n: usize = desc.node_count;
        const raw_nodes = desc.nodes[0..n];
        const raw_edges = desc.edges[0..desc.edge_count];

        for (raw_nodes) |node| {
            if (node.func != null and node.item_count > 0 and node.grain == 0) {
                return error.InvalidGrain;
            }
        }

        const dedup = try deduplicateEdges(gpa, n, raw_edges);
        defer gpa.free(dedup);

        const nodes = try gpa.alloc(CompiledNode, n);
        errdefer gpa.free(nodes);

        const edge_targets = try gpa.alloc(u32, dedup.len);
        errdefer gpa.free(edge_targets);

        const states = try gpa.alloc(NodeState, n);
        errdefer gpa.free(states);

        try buildCsrAndCheckAcyclic(gpa, raw_nodes, dedup, nodes, edge_targets);
        for (states) |*st| {
            st.* = .{
                .remaining_deps = .init(0),
                .next_item = .init(0),
                .remaining_chunks = .init(0),
            };
        }

        return .{ .nodes = nodes, .edge_targets = edge_targets, .states = states };
    }

    /// Освобождает все буферы графа.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        if (self.nodes.len > 0) gpa.free(self.nodes);
        if (self.edge_targets.len > 0) gpa.free(self.edge_targets);
        if (self.states.len > 0) gpa.free(self.states);
        self.* = .empty;
    }

    /// Сбрасывает счётчики прогона перед запуском.
    pub fn resetRunState(self: *Self) void {
        assert(self.nodes.len == self.states.len);
        for (self.nodes, self.states) |node, *st| {
            st.remaining_deps.store(node.in_degree, .monotonic);
            st.next_item.store(0, .monotonic);
            st.remaining_chunks.store(node.chunk_count, .monotonic);
        }
    }

    fn deduplicateEdges(gpa: Allocator, n: usize, raw: []const Edge) ErrorCompile![]Edge {
        var list: std.ArrayList(Edge) = .empty;
        errdefer list.deinit(gpa);

        for (raw) |edge| {
            if (edge.before >= n or edge.after >= n or edge.before == edge.after) {
                return error.InvalidEdge;
            }
            try list.append(gpa, edge);
        }

        const Ctx = struct {
            pub fn lessThan(_: @This(), a: Edge, b: Edge) bool {
                if (a.before != b.before) return a.before < b.before;
                return a.after < b.after;
            }
        };
        std.mem.sort(Edge, list.items, Ctx{}, Ctx.lessThan);

        var write_idx: usize = 0;
        for (list.items) |edge| {
            const dup = write_idx > 0 and
                list.items[write_idx - 1].before == edge.before and
                list.items[write_idx - 1].after == edge.after;
            if (!dup) {
                list.items[write_idx] = edge;
                write_idx += 1;
            }
        }
        list.shrinkRetainingCapacity(write_idx);
        return list.toOwnedSlice(gpa);
    }

    fn buildCsrAndCheckAcyclic(gpa: Allocator, raw: []const NodeDesc, edges: []const Edge, out_nodes: []CompiledNode, out_targets: []u32) ErrorCompile!void {
        const n = raw.len;
        const out_counts = try gpa.alloc(u32, n);
        defer gpa.free(out_counts);
        @memset(out_counts, 0);

        const in_counts = try gpa.alloc(u32, n);
        defer gpa.free(in_counts);
        @memset(in_counts, 0);

        for (edges) |e| {
            out_counts[e.before] += 1;
            in_counts[e.after] += 1;
        }

        var cursor: u32 = 0;
        for (raw, 0..) |node, i| {
            const active = node.func != null and node.item_count > 0;
            const chunks: u32 = if (active) (node.item_count - 1) / node.grain + 1 else 0;
            out_nodes[i] = .{
                .func = node.func,
                .ctx = node.ctx,
                .item_count = if (active) node.item_count else 0,
                .grain = if (active) node.grain else 1,
                .chunk_count = chunks,
                .in_degree = in_counts[i],
                .edge_start = cursor,
                .edge_end = cursor + out_counts[i],
                .priority = node.priority,
                .affinity = node.affinity,
                .worker_index = node.worker_index,
            };
            cursor += out_counts[i];
        }

        const fill = try gpa.alloc(u32, n);
        defer gpa.free(fill);
        for (out_nodes, 0..) |node, i| fill[i] = node.edge_start;

        for (edges) |e| {
            out_targets[fill[e.before]] = e.after;
            fill[e.before] += 1;
        }

        var queue: std.ArrayList(u32) = .empty;
        defer queue.deinit(gpa);
        for (in_counts, 0..) |deg, i| {
            if (deg == 0) try queue.append(gpa, @intCast(i));
        }

        var visited: usize = 0;
        while (visited < queue.items.len) : (visited += 1) {
            const u = queue.items[visited];
            for (out_targets[out_nodes[u].edge_start..out_nodes[u].edge_end]) |v| {
                in_counts[v] -= 1;
                if (in_counts[v] == 0) try queue.append(gpa, v);
            }
        }
        if (visited != n) return error.CyclicDependency;
    }
};

test "Graph: deduplicates edges and computes CSR offsets" {
    const Dummy = struct {
        fn noop(_: u32, _: u32, _: ?*anyopaque) callconv(.c) void {}
    };

    const gpa = std.testing.allocator;
    const nodes = [_]NodeDesc{
        .{ .func = Dummy.noop, .ctx = null, .item_count = 10, .grain = 4, .priority = .normal, .affinity = .any, .worker_index = 0 },
        .{ .func = null, .ctx = null, .item_count = 0, .grain = 0, .priority = .low, .affinity = .main_thread, .worker_index = 0 },
    };
    const edges = [_]Edge{
        .{ .before = 0, .after = 1 },
        .{ .before = 0, .after = 1 },
    };

    var graph = try Graph.compile(gpa, .{
        .nodes = &nodes,
        .node_count = nodes.len,
        .edges = &edges,
        .edge_count = edges.len,
    });
    defer graph.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 3), graph.nodes[0].chunk_count);
    try std.testing.expectEqual(@as(u32, 0), graph.nodes[1].chunk_count);
    try std.testing.expectEqual(@as(u32, 1), graph.nodes[1].in_degree);
    try std.testing.expectEqual(@as(usize, 1), graph.edge_targets.len);
}

test "Graph: rejects cycles, invalid edges, and zero grain" {
    const Dummy = struct {
        fn noop(_: u32, _: u32, _: ?*anyopaque) callconv(.c) void {}
    };

    const gpa = std.testing.allocator;
    const nodes = [_]NodeDesc{
        .{ .func = Dummy.noop, .ctx = null, .item_count = 4, .grain = 1, .priority = .normal, .affinity = .any, .worker_index = 0 },
        .{ .func = Dummy.noop, .ctx = null, .item_count = 4, .grain = 1, .priority = .normal, .affinity = .any, .worker_index = 0 },
    };
    const cycle = [_]Edge{
        .{ .before = 0, .after = 1 },
        .{ .before = 1, .after = 0 },
    };
    try std.testing.expectError(error.CyclicDependency, Graph.compile(gpa, .{
        .nodes = &nodes,
        .node_count = nodes.len,
        .edges = &cycle,
        .edge_count = cycle.len,
    }));

    const self_loop = [_]Edge{.{ .before = 0, .after = 0 }};
    try std.testing.expectError(error.InvalidEdge, Graph.compile(gpa, .{
        .nodes = &nodes,
        .node_count = nodes.len,
        .edges = &self_loop,
        .edge_count = self_loop.len,
    }));

    const bad_grain = [_]NodeDesc{
        .{ .func = Dummy.noop, .ctx = null, .item_count = 4, .grain = 0, .priority = .normal, .affinity = .any, .worker_index = 0 },
    };
    try std.testing.expectError(error.InvalidGrain, Graph.compile(gpa, .{
        .nodes = &bad_grain,
        .node_count = 1,
        .edges = &.{},
        .edge_count = 0,
    }));
}

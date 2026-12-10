const graph = @import("graph.zig");
pub const Affinity = graph.Affinity;
pub const CompiledNode = graph.CompiledNode;
pub const Edge = graph.Edge;
pub const Graph = graph.Graph;
pub const GraphDesc = graph.GraphDesc;
pub const NodeDesc = graph.NodeDesc;
pub const NodeState = graph.NodeState;
pub const Priority = graph.Priority;
pub const TaskFn = graph.TaskFn;

pub const ThreadManager = @import("thread_manager.zig").ThreadManager;

test {
    _ = @import("graph.zig");
    _ = @import("thread_manager.zig");
}

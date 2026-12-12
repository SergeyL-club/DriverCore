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

const thread_manager = @import("thread_manager.zig");
pub const ThreadManager = thread_manager.ThreadManager;
pub const activateNode = thread_manager.activateNode;
pub const finishNode = thread_manager.finishNode;
pub const ActiveRun = thread_manager.ActiveRun;
pub const RunScratch = thread_manager.RunScratch;
pub const stepWorker = thread_manager.stepWorker;

test {
    _ = @import("graph.zig");
    _ = @import("thread_manager.zig");
}

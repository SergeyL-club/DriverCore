const build = @import("pipeline_build.zig");
pub const BuiltPlan = build.BuiltPlan;
pub const PlanRef = build.PlanRef;
pub const buildGraph = build.buildGraph;
pub const buildPlan = build.buildPlan;
pub const attachGraph = build.attachGraph;
pub const attachPlan = build.attachPlan;
pub const deinitGraph = build.deinitGraph;
pub const deinitPlan = build.deinitPlan;
pub const swapPlan = build.swapPlan;
pub const getPlan = build.getPlan;
pub const NodeMeta = build.NodeMeta;

const query_dispatch = @import("query_dispatch.zig");
pub const initBinding = query_dispatch.initBinding;
pub const runBinding = query_dispatch.runBinding;
pub const setDispatchDt = query_dispatch.setDispatchDt;
pub const refreshDispatchPages = query_dispatch.refreshDispatchPages;
pub const DispatchPtr = query_dispatch.DispatchPtr;
pub const QueryBinding = query_dispatch.QueryBinding;
pub const QueryDispatch = query_dispatch.QueryDispatch;

const package_schedule = @import("package_schedule.zig");
pub const collectPackageSchedule = package_schedule.collectPackageSchedule;
pub const registerQuerySystem = package_schedule.registerQuerySystem;

test {
    _ = @import("pipeline_build.zig");
    _ = @import("query_dispatch.zig");
    _ = @import("package_schedule.zig");
}

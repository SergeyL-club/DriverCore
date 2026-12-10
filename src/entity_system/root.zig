const components = @import("components.zig");

pub const PLAN_FRONT = components.PLAN_FRONT;
pub const PLAN_BACK = components.PLAN_BACK;
pub const SystemFn = components.SystemFn;
pub const ComponentAccess = components.ComponentAccess;
pub const PhaseComp = components.PhaseComp;
pub const SystemComp = components.SystemComp;
pub const PipelineComp = components.PipelineComp;

const ops = @import("ops.zig");
pub const PhaseDesc = ops.PhaseDesc;
pub const SystemDesc = ops.SystemDesc;
pub const createPhase = ops.createPhase;
pub const createSystem = ops.createSystem;
pub const createPipeline = ops.createPipeline;
pub const retireFromBack = ops.retireFromBack;
pub const releaseFront = ops.releaseFront;
pub const destroyPhase = ops.destroyPhase;
pub const destroySystem = ops.destroySystem;
pub const destroyPipeline = ops.destroyPipeline;
pub const retireByOwner = ops.retireByOwner;

test {
    _ = @import("ops.zig");
    _ = @import("components.zig");
}

pub const Layout = @import("layout.zig").Layout;

const slices = @import("slices.zig");
pub const SliceView = slices.SliceView;
pub const SliceViewMutable = slices.SliceViewMutable;
pub const SliceViewConst = slices.SliceViewConst;
pub const SliceStrideView = slices.SliceStrideView;
pub const SliceStrideViewMutable = slices.SliceStrideViewMutable;
pub const SliceStrideViewConst = slices.SliceStrideViewConst;
pub const Mutability = slices.Mutability;

const ids = @import("ids.zig");
pub const EntityID = ids.EntityID;
pub const ComponentID = ids.ComponentID;
pub const ResourceID = ids.ResourceID;
pub const ResourceHandle = ids.ResourceHandle;

const package_schema = @import("package_schema.zig");
pub const ExportSchema = package_schema.ExportSchema;
pub const ExportsOut = package_schema.ExportsOut;
pub const ExportSpec = package_schema.ExportSpec;
pub const ImportSchema = package_schema.ImportSchema;
pub const ImportsOut = package_schema.ImportsOut;
pub const ImportSpec = package_schema.ImportSpec;
pub const PackageInfo = package_schema.PackageInfo;
pub const ServiceEntry = package_schema.ServiceEntry;
pub const Version = package_schema.Version;
pub const RequireEntry = package_schema.RequireEntry;
pub const RequireSchema = package_schema.RequireSchema;
pub const RequiresOut = package_schema.RequiresOut;
pub const RequireSpec = package_schema.RequireSpec;

const schedule_schema = @import("schedule_schema.zig");
pub const PhaseEntry = schedule_schema.PhaseEntry;
pub const PhaseOpts = schedule_schema.PhaseOpts;
pub const PhaseSchema = schedule_schema.PhaseSchema;
pub const PhasesOut = schedule_schema.PhasesOut;
pub const PhaseSpec = schedule_schema.PhaseSpec;
pub const QuerySchema = schedule_schema.QuerySchema;
pub const QueryTerm = schedule_schema.QueryTerm;
pub const QueryTermKind = schedule_schema.QueryTermKind;
pub const SystemAffinity = schedule_schema.SystemAffinity;
pub const SystemEntry = schedule_schema.SystemEntry;
pub const SystemOpts = schedule_schema.SystemOpts;
pub const SystemSchema = schedule_schema.SystemSchema;
pub const SystemsOut = schedule_schema.SystemsOut;
pub const SystemSpec = schedule_schema.SystemSpec;
pub const QueryCallback = schedule_schema.QueryCallback;

pub const AllocatorApi = @import("allocator_api.zig").AllocatorApi;

const query_view = @import("query_view.zig");
pub const PageBatch = query_view.PageBatch;
pub const QueryView = query_view.QueryView;

pub const PackagesApi = @import("package_api.zig").PackagesApi;
pub const CommandsApi = @import("commands.zig").CommandsApi;
pub const AppApi = @import("app_api.zig").AppApi;
pub const ResourcesApi = @import("resources_api.zig").ResourcesApi;

test {
    _ = @import("layout.zig");
    _ = @import("slices.zig");
    _ = @import("ids.zig");
    _ = @import("package_schema.zig");
    _ = @import("schedule_schema.zig");
    _ = @import("allocator_api.zig");
    _ = @import("query_view.zig");
    _ = @import("package_api.zig");
    _ = @import("commands.zig");
    _ = @import("app_api.zig");
    _ = @import("resources_api.zig");
}

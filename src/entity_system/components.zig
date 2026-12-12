const std = @import("std");
const sdk = @import("sdk");
const threads = @import("threads");
const entity_link = @import("entity_link");

const Allocator = std.mem.Allocator;

const EntityID = sdk.EntityID;
const ComponentID = sdk.ComponentID;

const Affinity = threads.Affinity;
const Priority = threads.Priority;

const LinkAccess = entity_link.LinkAccess;

/// Бит тега сущности, входящей в активный план (`front`).
pub const PLAN_FRONT: u64 = 1 << 0;
/// Бит тега сущности, входящей в черновик (`back`).
pub const PLAN_BACK: u64 = 1 << 1;

/// C-ABI функция исполнения системы.
pub const SystemFn = *const fn (worker_index: u32, item_index: u32, ctx: ?*anyopaque) callconv(.c) void;

/// Факт доступа системы к компоненту.
pub const ComponentAccess = extern struct {
    component_id: ComponentID,
    writable: bool,
};

/// Компонент сущности-фазы.
pub const PhaseComp = struct {
    pub const Self = @This();

    name: []const u8,
    order: i32,
    after_phase: []const u8,
    needs_barrier: bool,
    owner: EntityID,
    /// Фиксированная частота обновления в Гц (0 = переменная фаза, выполняется раз в кадр).
    fixed_hz: f32,

    /// Пустой компонент фазы.
    pub const empty: Self = .{
        .name = "",
        .order = 0,
        .after_phase = "",
        .needs_barrier = false,
        .owner = .empty,
        .fixed_hz = 0,
    };

    /// Освобождает владеющие строки фазы.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        if (self.name.len != 0) gpa.free(self.name);
        if (self.after_phase.len != 0) gpa.free(self.after_phase);
        self.* = .empty;
    }
};

/// Компонент сущности-системы.
pub const SystemComp = struct {
    pub const Self = @This();

    name: []const u8,
    phase_name: []const u8,
    callback: SystemFn,
    query_callback: ?sdk.QueryCallback,
    user_ctx: ?*anyopaque,
    components: []ComponentAccess,
    with_components: []ComponentID,
    without_components: []ComponentID,
    links: []LinkAccess,
    priority: Priority,
    affinity: Affinity,
    worker_index: u16,
    owner: EntityID,
    single_threaded: bool,

    /// Пустой компонент системы.
    pub const empty: Self = .{
        .name = "",
        .phase_name = "",
        .callback = noopCallback,
        .query_callback = null,
        .user_ctx = null,
        .components = &.{},
        .with_components = &.{},
        .without_components = &.{},
        .links = &.{},
        .priority = .normal,
        .affinity = .any,
        .worker_index = 0,
        .owner = .empty,
        .single_threaded = false,
    };

    /// Освобождает строки и срезы доступов системы.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        if (self.name.len != 0) gpa.free(self.name);
        if (self.phase_name.len != 0) gpa.free(self.phase_name);
        if (self.components.len != 0) gpa.free(self.components);
        if (self.with_components.len != 0) gpa.free(self.with_components);
        if (self.without_components.len != 0) gpa.free(self.without_components);
        if (self.links.len != 0) gpa.free(self.links);
        self.* = .empty;
    }

    fn noopCallback(_: u32, _: u32, _: ?*anyopaque) callconv(.c) void {}
};

/// Компонент сущности-пайплайна.
pub const PipelineComp = struct {
    pub const Self = @This();

    name: []const u8,

    /// Пустой компонент пайплайна.
    pub const empty: Self = .{
        .name = "",
    };

    /// Освобождает имя пайплайна.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        if (self.name.len != 0) gpa.free(self.name);
        self.* = .empty;
    }
};

test "PhaseComp: empty defaults and deinit reset" {
    const gpa = std.testing.allocator;
    var phase: PhaseComp = .{
        .name = try gpa.dupe(u8, "Physics"),
        .order = 5,
        .after_phase = try gpa.dupe(u8, "Input"),
        .needs_barrier = true,
        .owner = .empty,
        .fixed_hz = 0,
    };
    phase.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), phase.name.len);
    try std.testing.expectEqual(@as(usize, 0), phase.after_phase.len);
    try std.testing.expect(!phase.needs_barrier);
}

test "SystemComp: empty defaults and deinit frees owned slices" {
    const gpa = std.testing.allocator;
    const comps = try gpa.alloc(ComponentAccess, 1);
    comps[0] = .{ .component_id = .fromU64(3), .writable = true };
    const links = try gpa.alloc(LinkAccess, 1);
    links[0] = .{ .link_id = .fromU64(4), .target_component = .fromU64(3), .writable = false };

    var sys: SystemComp = .empty;
    sys.name = try gpa.dupe(u8, "physics.step");
    sys.phase_name = try gpa.dupe(u8, "Physics");
    sys.components = comps;
    sys.links = links;
    sys.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), sys.name.len);
    try std.testing.expectEqual(@as(usize, 0), sys.phase_name.len);
    try std.testing.expectEqual(@as(usize, 0), sys.components.len);
    try std.testing.expectEqual(@as(usize, 0), sys.links.len);
}

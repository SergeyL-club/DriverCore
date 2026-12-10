const std = @import("std");
const sdk = @import("sdk");
const entity_store = @import("entity_store");
const mod = @import("root.zig");

const Allocator = std.mem.Allocator;

const EntityID = sdk.EntityID;

const World = entity_store.World;

const NamedService = mod.NamedService;
const PackageComp = mod.PackageComp;

pub const StartPackageFn = *const fn (
    world: *World,
    gpa: Allocator,
    entity: EntityID,
    builtins: []const NamedService,
) anyerror!void;

/// Запускает `entities` в порядке `exports -> imports`.
pub fn startPackagesOrdered(
    world: *World,
    gpa: Allocator,
    entities: []const EntityID,
    builtins: []const NamedService,
    started_order: ?*std.ArrayListUnmanaged(EntityID),
) !void {
    return startPackagesWith(world, gpa, entities, builtins, mod.startDynPackage, started_order);
}

/// Запускает `entities` в порядке `exports -> imports` через `startFn`.
pub fn startPackagesWith(
    world: *World,
    gpa: Allocator,
    entities: []const EntityID,
    builtins: []const NamedService,
    startFn: StartPackageFn,
    started_order: ?*std.ArrayListUnmanaged(EntityID),
) !void {
    const n = entities.len;
    if (n == 0) return;

    const comp_id = world.registry.getIdByName(@typeName(PackageComp)) orelse return error.PackageNotFound;

    const started = try gpa.alloc(bool, n);
    defer gpa.free(started);
    @memset(started, false);

    var done: usize = 0;
    while (done != n) {
        var progressed = false;

        for (entities, 0..) |entity, i| {
            if (started[i]) continue;
            const pkg = world.getComponent(PackageComp, entity, comp_id) orelse return error.PackageNotFound;
            if (pkg.active) {
                started[i] = true;
                done += 1;
                progressed = true;
                continue;
            }

            if (!canStart(world, entities, comp_id, pkg, builtins)) continue;
            try startFn(world, gpa, entity, builtins);
            if (started_order) |out| try out.append(gpa, entity);
            started[i] = true;
            done += 1;
            progressed = true;
        }

        if (!progressed) return error.CyclicOrMissingPackageImports;
    }
}

fn canStart(
    world: *World,
    batch: []const EntityID,
    comp_id: sdk.ComponentID,
    pkg: *const PackageComp,
    builtins: []const NamedService,
) bool {
    for (pkg.imports) |req| {
        if (req.optional) continue;
        if (hasBuiltin(builtins, req.name)) continue;
        if (mod.findExport(world, req.name) != null) continue;

        if (batchExports(world, batch, comp_id, req.name)) return false;
    }
    return true;
}

fn hasBuiltin(builtins: []const NamedService, name: []const u8) bool {
    for (builtins) |srv| {
        if (std.mem.eql(u8, srv.name, name)) return true;
    }
    return false;
}

fn batchExports(world: *World, batch: []const EntityID, comp_id: sdk.ComponentID, name: []const u8) bool {
    for (batch) |entity| {
        const pkg = world.getComponent(PackageComp, entity, comp_id) orelse continue;
        if (pkg.active) continue;
        for (pkg.exports) |slot| {
            if (std.mem.eql(u8, slot.name, name)) return true;
        }
    }
    return false;
}

test "order: starts provider before consumer and rejects cycles" {
    const Runner = struct {
        var order_log: [2]u8 = .{ 0, 0 };
        var order_len: usize = 0;

        fn startMem(world: *World, _: Allocator, entity: EntityID, _: []const NamedService) anyerror!void {
            try mod.startPackage(world, entity);
        }

        fn initProvider(_: []const NamedService, exports: []NamedService) bool {
            order_log[order_len] = 'P';
            order_len += 1;
            exports[0].handle = .{ .ctx = null, .vtable = @ptrFromInt(16) };
            return true;
        }

        fn initConsumer(_: []const NamedService, _: []NamedService) bool {
            order_log[order_len] = 'C';
            order_len += 1;
            return true;
        }
    };

    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    Runner.order_log = .{ 0, 0 };
    Runner.order_len = 0;

    const consumer = try mod.createPackage(&world, gpa, .{
        .name = "consumer",
        .import_names = &.{"svc.a"},
        .lifecycle = .{ .init = Runner.initConsumer },
    });
    const provider = try mod.createPackage(&world, gpa, .{
        .name = "provider",
        .export_names = &.{"svc.a"},
        .lifecycle = .{ .init = Runner.initProvider },
    });

    var started_order: std.ArrayListUnmanaged(EntityID) = .empty;
    defer started_order.deinit(gpa);

    try startPackagesWith(&world, gpa, &.{ consumer, provider }, &.{}, Runner.startMem, &started_order);
    try std.testing.expectEqualStrings("PC", Runner.order_log[0..Runner.order_len]);
    try std.testing.expectEqual(@as(usize, 2), started_order.items.len);
    try std.testing.expect(started_order.items[0].eql(provider));
    try std.testing.expect(started_order.items[1].eql(consumer));

    const cyc_a = try mod.createPackage(&world, gpa, .{
        .name = "cyc_a",
        .import_names = &.{"svc.b"},
        .export_names = &.{"svc.c"},
        .lifecycle = .{ .init = Runner.initConsumer },
    });
    const cyc_b = try mod.createPackage(&world, gpa, .{
        .name = "cyc_b",
        .import_names = &.{"svc.c"},
        .export_names = &.{"svc.b"},
        .lifecycle = .{ .init = Runner.initConsumer },
    });

    try std.testing.expectError(
        error.CyclicOrMissingPackageImports,
        startPackagesWith(&world, gpa, &.{ cyc_a, cyc_b }, &.{}, Runner.startMem, &started_order),
    );

    try mod.destroyPackage(&world, gpa, cyc_b);
    try mod.destroyPackage(&world, gpa, cyc_a);
    try mod.destroyPackage(&world, gpa, consumer);
    try mod.destroyPackage(&world, gpa, provider);
}

test "order: tracks partial start before failure" {
    const Runner = struct {
        fn startFailSecond(world: *World, _: Allocator, entity: EntityID, _: []const NamedService) anyerror!void {
            const comp_id = world.registry.getIdByName(@typeName(PackageComp)).?;
            const pkg = world.getComponent(PackageComp, entity, comp_id).?;
            if (std.mem.eql(u8, pkg.name, "second")) return error.PackageInitFailed;
            try mod.startPackage(world, entity);
        }

        fn initOk(_: []const NamedService, _: []NamedService) bool {
            return true;
        }
    };

    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    const first = try mod.createPackage(&world, gpa, .{
        .name = "first",
        .lifecycle = .{ .init = Runner.initOk },
    });
    const second = try mod.createPackage(&world, gpa, .{
        .name = "second",
        .lifecycle = .{ .init = Runner.initOk },
    });

    var started: std.ArrayListUnmanaged(EntityID) = .empty;
    defer started.deinit(gpa);

    try std.testing.expectError(
        error.PackageInitFailed,
        startPackagesWith(&world, gpa, &.{ first, second }, &.{}, Runner.startFailSecond, &started),
    );
    try std.testing.expectEqual(@as(usize, 1), started.items.len);
    try std.testing.expect(started.items[0].eql(first));

    try mod.destroyPackage(&world, gpa, second);
    try mod.destroyPackage(&world, gpa, first);
}

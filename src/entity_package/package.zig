const std = @import("std");
const sdk = @import("sdk");
const entity_store = @import("entity_store");

const Allocator = std.mem.Allocator;

const EntityID = sdk.EntityID;

const World = entity_store.World;

/// C-ABI пара указателей на сервис пакета (`ctx + vtable`).
pub const ServiceHandle = extern struct {
    pub const Self = @This();

    ctx: ?*anyopaque,
    vtable: ?*const anyopaque,

    /// Пустой неинициализированный сервис.
    pub const empty: Self = .{
        .ctx = null,
        .vtable = null,
    };
};

/// Именованная запись импорта или экспорта пакета.
pub const NamedService = struct {
    /// Имя сервиса в реестре пакетов.
    name: []const u8,
    /// Разрешённая пара `ctx + vtable`.
    handle: ServiceHandle,
    /// Допускается ли отсутствие сервиса.
    optional: bool = false,
};

/// Контракт жизненного цикла пакета (`init` / `reload` / `deinit`).
pub const Lifecycle = struct {
    /// Инициализация пакета при первом запуске.
    init: *const fn (imports: []const NamedService, exports: []NamedService) bool,
    /// Обновление импортов и `vtable` при перезагрузке.
    reload: ?*const fn (imports: []const NamedService, exports: []NamedService) bool = null,
    /// Освобождение ресурсов пакета при выгрузке.
    deinit: ?*const fn (imports: []const NamedService, exports: []NamedService) void = null,
};

/// Компонент сущности-пакета в `World`.
pub const PackageComp = struct {
    pub const Self = @This();

    name: []const u8,
    imports: []NamedService,
    exports: []NamedService,
    lifecycle: Lifecycle,
    active: bool,

    /// Пустой компонент пакета.
    pub const empty: Self = .{
        .name = "",
        .imports = &.{},
        .exports = &.{},
        .lifecycle = .{ .init = noopInit },
        .active = false,
    };

    /// Освобождает владеющие строки и срезы сервисов.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        if (self.name.len != 0) gpa.free(self.name);
        freeServices(gpa, self.imports);
        freeServices(gpa, self.exports);
        self.* = .empty;
    }

    fn noopInit(_: []const NamedService, _: []NamedService) bool {
        return true;
    }
};

/// Описание создаваемой сущности-пакета.
pub const PackageDesc = struct {
    /// Уникальное имя пакета.
    name: []const u8,
    /// Имена импортируемых сервисов.
    import_names: []const []const u8 = &.{},
    /// Имена экспортируемых сервисов.
    export_names: []const []const u8 = &.{},
    /// Флаги опциональности для `import_names`.
    import_optional: []const bool = &.{},
    /// Хуки жизненного цикла пакета.
    lifecycle: Lifecycle,
};

fn dupeServiceSlots(gpa: Allocator, names: []const []const u8, optional_flags: []const bool) Allocator.Error![]NamedService {
    if (names.len == 0) return &.{};

    const slots = try gpa.alloc(NamedService, names.len);
    var i: usize = 0;
    errdefer {
        var j: usize = 0;
        while (j != i) : (j += 1) gpa.free(slots[j].name);
        gpa.free(slots);
    }

    while (i != names.len) : (i += 1) {
        slots[i] = .{
            .name = try gpa.dupe(u8, names[i]),
            .handle = .empty,
            .optional = if (i < optional_flags.len) optional_flags[i] else false,
        };
    }
    return slots;
}

fn freeServices(gpa: Allocator, slots: []NamedService) void {
    if (slots.len == 0) return;
    for (slots) |slot| gpa.free(slot.name);
    gpa.free(slots);
}

/// Создаёт сущность-пакет в `world`.
pub fn createPackage(world: *World, gpa: Allocator, desc: PackageDesc) !EntityID {
    if (desc.name.len == 0) return error.EmptyName;

    const comp_id = try world.register(gpa, PackageComp);
    const name = try gpa.dupe(u8, desc.name);
    errdefer gpa.free(name);

    const imports = try dupeServiceSlots(gpa, desc.import_names, desc.import_optional);
    errdefer freeServices(gpa, imports);

    const exports = try dupeServiceSlots(gpa, desc.export_names, &.{});
    errdefer freeServices(gpa, exports);

    const entity = try world.spawn(gpa);
    errdefer world.destroy(gpa, entity) catch {};

    try world.addComponent(gpa, entity, comp_id, PackageComp{
        .name = name,
        .imports = imports,
        .exports = exports,
        .lifecycle = desc.lifecycle,
        .active = false,
    });
    return entity;
}

/// Разрешает импорты из `world` и вызывает `lifecycle.init`.
pub fn startPackage(world: *World, entity: EntityID) !void {
    const pkg = getPackage(world, entity) orelse return error.PackageNotFound;
    if (pkg.active) return;

    try resolveImports(world, entity, pkg.imports);
    if (!pkg.lifecycle.init(pkg.imports, pkg.exports)) return error.PackageInitFailed;
    pkg.active = true;
}

/// Подменяет хуки и зовёт `reload`, сохраняя `exports` и `ctx`.
pub fn reloadPackage(world: *World, entity: EntityID, next_lifecycle: Lifecycle) !void {
    const pkg = getPackage(world, entity) orelse return error.PackageNotFound;
    if (!pkg.active) return error.PackageNotActive;

    try resolveImports(world, entity, pkg.imports);
    const reload_fn = next_lifecycle.reload orelse {
        pkg.lifecycle = next_lifecycle;
        return;
    };

    if (!reload_fn(pkg.imports, pkg.exports)) return error.PackageReloadFailed;
    pkg.lifecycle = next_lifecycle;
}

/// Вызывает `deinit`, чистит память и удаляет сущность пакета.
pub fn destroyPackage(world: *World, gpa: Allocator, entity: EntityID) !void {
    if (getPackage(world, entity)) |pkg| {
        if (pkg.active) {
            if (pkg.lifecycle.deinit) |deinit_fn| {
                deinit_fn(pkg.imports, pkg.exports);
            }
            pkg.active = false;
        }
        pkg.deinit(gpa);
    }
    try world.destroy(gpa, entity);
}

/// Ищет экспортируемый сервис по имени среди активных пакетов.
pub fn findExport(world: *World, name: []const u8) ?ServiceHandle {
    const comp_id = world.registry.getIdByName(@typeName(PackageComp)) orelse return null;
    for (world.archetypes.getArchetypesWith(comp_id)) |arch_idx| {
        const arch = world.archetypes.get(arch_idx);
        const col = arch.getColumn(comp_id) orelse continue;
        var row: usize = 0;
        while (row != arch.rowCount()) : (row += 1) {
            const pkg: *const PackageComp = @ptrCast(@alignCast(col.getRawPtr(row)));
            if (!pkg.active) continue;
            for (pkg.exports) |slot| {
                if (std.mem.eql(u8, slot.name, name)) return slot.handle;
            }
        }
    }
    return null;
}

/// Ищет сущность пакета по имени `name`.
pub fn findPackageByName(world: *World, name: []const u8) ?EntityID {
    const comp_id = world.registry.getIdByName(@typeName(PackageComp)) orelse return null;
    for (world.archetypes.getArchetypesWith(comp_id)) |arch_idx| {
        const arch = world.archetypes.get(arch_idx);
        const col = arch.getColumn(comp_id) orelse continue;
        var row: usize = 0;
        while (row != arch.rowCount()) : (row += 1) {
            const pkg: *const PackageComp = @ptrCast(@alignCast(col.getRawPtr(row)));
            if (std.mem.eql(u8, pkg.name, name)) return arch.entities.getPtr(row).*;
        }
    }
    return null;
}

/// Возвращает `true`, если активный пакет обязательно импортирует экспорт `target`.
pub fn hasActiveDependent(world: *World, target: EntityID) bool {
    const comp_id = world.registry.getIdByName(@typeName(PackageComp)) orelse return false;
    const victim = world.getComponent(PackageComp, target, comp_id) orelse return false;
    if (victim.exports.len == 0) return false;

    for (world.archetypes.getArchetypesWith(comp_id)) |arch_idx| {
        const arch = world.archetypes.get(arch_idx);
        const col = arch.getColumn(comp_id) orelse continue;
        var row: usize = 0;
        while (row != arch.rowCount()) : (row += 1) {
            const candidate = arch.entities.getPtr(row).*;
            if (candidate.eql(target)) continue;
            const pkg: *const PackageComp = @ptrCast(@alignCast(col.getRawPtr(row)));
            if (!pkg.active) continue;
            for (pkg.imports) |req| {
                if (req.optional) continue;
                for (victim.exports) |exp| {
                    if (std.mem.eql(u8, req.name, exp.name)) return true;
                }
            }
        }
    }
    return false;
}

fn getPackage(world: *World, entity: EntityID) ?*PackageComp {
    const comp_id = world.registry.getIdByName(@typeName(PackageComp)) orelse return null;
    return world.getComponent(PackageComp, entity, comp_id);
}

fn resolveImports(world: *World, self_entity: EntityID, imports: []NamedService) !void {
    const comp_id = world.registry.getIdByName(@typeName(PackageComp)) orelse return error.MissingImport;
    for (imports) |*req| {
        var found: ?ServiceHandle = null;
        for (world.archetypes.getArchetypesWith(comp_id)) |arch_idx| {
            const arch = world.archetypes.get(arch_idx);
            const col = arch.getColumn(comp_id) orelse continue;
            var row: usize = 0;
            while (row != arch.rowCount()) : (row += 1) {
                const candidate = arch.entities.getPtr(row).*;
                if (candidate.eql(self_entity)) continue;
                const pkg: *const PackageComp = @ptrCast(@alignCast(col.getRawPtr(row)));
                if (!pkg.active) continue;
                for (pkg.exports) |slot| {
                    if (std.mem.eql(u8, slot.name, req.name)) {
                        found = slot.handle;
                        break;
                    }
                }
                if (found != null) break;
            }
            if (found != null) break;
        }

        if (found) |handle| {
            req.handle = handle;
        } else if (req.optional) {
            req.handle = .empty;
        } else {
            return error.MissingImport;
        }
    }
}

test "entity_package: exports to imports, reload keeps ctx, and rollback on failure" {
    const State = struct { value: u32 };
    const VTable = struct { read: *const fn (ctx: ?*anyopaque) callconv(.c) u32 };

    const Hooks = struct {
        var state_storage: State = .{ .value = 41 };
        const vt_v1: VTable = .{ .read = readV1 };
        const vt_v2: VTable = .{ .read = readV2 };

        fn readV1(raw: ?*anyopaque) callconv(.c) u32 {
            const st: *const State = @ptrCast(@alignCast(raw.?));
            return st.value;
        }

        fn readV2(raw: ?*anyopaque) callconv(.c) u32 {
            const st: *const State = @ptrCast(@alignCast(raw.?));
            return st.value + 1;
        }

        fn initPhysics(_: []const NamedService, exports: []NamedService) bool {
            state_storage = .{ .value = 41 };
            exports[0].handle = .{ .ctx = &state_storage, .vtable = &vt_v1 };
            return true;
        }

        fn reloadOk(_: []const NamedService, exports: []NamedService) bool {
            exports[0].handle.vtable = &vt_v2;
            return true;
        }

        fn reloadFail(_: []const NamedService, _: []NamedService) bool {
            return false;
        }

        fn deinitPhysics(_: []const NamedService, exports: []NamedService) void {
            exports[0].handle = .empty;
        }

        fn initGame(_: []const NamedService, _: []NamedService) bool {
            return true;
        }
    };

    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    const physics = try createPackage(&world, gpa, .{
        .name = "physics",
        .export_names = &.{"PhysicsApi"},
        .lifecycle = .{ .init = Hooks.initPhysics, .deinit = Hooks.deinitPhysics },
    });
    const game = try createPackage(&world, gpa, .{
        .name = "game",
        .import_names = &.{"PhysicsApi"},
        .lifecycle = .{ .init = Hooks.initGame },
    });

    try std.testing.expectError(error.MissingImport, startPackage(&world, game));

    try startPackage(&world, physics);
    try startPackage(&world, game);

    const h1 = findExport(&world, "PhysicsApi").?;
    const vt1: *const VTable = @ptrCast(@alignCast(h1.vtable.?));
    try std.testing.expectEqual(@as(u32, 41), vt1.read(h1.ctx));

    try reloadPackage(&world, physics, .{
        .init = Hooks.initPhysics,
        .reload = Hooks.reloadOk,
        .deinit = Hooks.deinitPhysics,
    });
    const h2 = findExport(&world, "PhysicsApi").?;
    const vt2: *const VTable = @ptrCast(@alignCast(h2.vtable.?));
    try std.testing.expectEqual(h1.ctx, h2.ctx);
    try std.testing.expectEqual(@as(u32, 42), vt2.read(h2.ctx));

    try std.testing.expectError(
        error.PackageReloadFailed,
        reloadPackage(&world, physics, .{ .init = Hooks.initPhysics, .reload = Hooks.reloadFail }),
    );

    try destroyPackage(&world, gpa, game);
    try destroyPackage(&world, gpa, physics);
}

test "entity_package: optional import resolves to empty when absent" {
    const Hooks = struct {
        fn initOptional(imports: []const NamedService, _: []NamedService) bool {
            return imports.len == 1 and
                imports[0].optional and
                imports[0].handle.ctx == null and
                imports[0].handle.vtable == null;
        }
    };

    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    const opt_pkg = try createPackage(&world, gpa, .{
        .name = "optional_consumer",
        .import_names = &.{"EditorApi"},
        .import_optional = &.{true},
        .lifecycle = .{ .init = Hooks.initOptional },
    });

    try startPackage(&world, opt_pkg);
    try destroyPackage(&world, gpa, opt_pkg);
}

test "entity_package: findPackageByName and hasActiveDependent guard unload" {
    const Hooks = struct {
        fn initProvider(_: []const NamedService, exports: []NamedService) bool {
            exports[0].handle = .{ .ctx = null, .vtable = @ptrFromInt(16) };
            return true;
        }

        fn initConsumer(_: []const NamedService, _: []NamedService) bool {
            return true;
        }
    };

    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    const provider = try createPackage(&world, gpa, .{
        .name = "physics",
        .export_names = &.{"physics.api"},
        .lifecycle = .{ .init = Hooks.initProvider },
    });
    const consumer = try createPackage(&world, gpa, .{
        .name = "ai",
        .import_names = &.{"physics.api"},
        .lifecycle = .{ .init = Hooks.initConsumer },
    });

    try startPackage(&world, provider);
    try startPackage(&world, consumer);

    try std.testing.expect(findPackageByName(&world, "physics").?.eql(provider));
    try std.testing.expectEqual(@as(?EntityID, null), findPackageByName(&world, "missing"));
    try std.testing.expect(hasActiveDependent(&world, provider));

    try destroyPackage(&world, gpa, consumer);
    try std.testing.expect(!hasActiveDependent(&world, provider));
    try destroyPackage(&world, gpa, provider);
}

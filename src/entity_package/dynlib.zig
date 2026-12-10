const std = @import("std");
const builtin = @import("builtin");
const sdk = @import("sdk");
const entity_store = @import("entity_store");
const mod = @import("root.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const EntityID = sdk.EntityID;

const World = entity_store.World;

const NamedService = mod.NamedService;
const PackageComp = mod.PackageComp;

const MAX_REQUIRES: usize = 16;

const DescribeFn = *const fn (info: *sdk.PackageInfo, requires: *sdk.RequiresOut, imports: *sdk.ImportsOut, exports: *sdk.ExportsOut) callconv(.c) bool;
const ScheduleFn = *const fn (*sdk.PhasesOut, *sdk.SystemsOut) callconv(.c) bool;
const InitFn = *const fn (*const sdk.ImportsOut, *sdk.ExportsOut) callconv(.c) bool;
const ReloadFn = *const fn (*const sdk.ImportsOut, *sdk.ExportsOut) callconv(.c) bool;
const DeinitFn = *const fn (*const sdk.ImportsOut, *const sdk.ExportsOut) callconv(.c) void;

const NativeLib = if (builtin.os.tag == .windows) struct {
    const win = std.os.windows;

    extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?win.HMODULE;
    extern "kernel32" fn FreeLibrary(hLibModule: win.HMODULE) callconv(.winapi) win.BOOL;
    extern "kernel32" fn GetProcAddress(hModule: win.HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?win.FARPROC;

    handle: win.HMODULE,

    pub fn open(path: []const u8) error{OpenFailed}!@This() {
        var path_w: [win.PATH_MAX_WIDE:0]u16 = undefined;
        const len = std.unicode.utf8ToUtf16Le(&path_w, path) catch return error.OpenFailed;
        path_w[len] = 0;

        const handle = LoadLibraryW(path_w[0..len :0]) orelse return error.OpenFailed;
        return .{ .handle = handle };
    }

    pub fn close(self: *@This()) void {
        _ = FreeLibrary(self.handle);
        self.handle = undefined;
    }

    pub fn lookup(self: *@This(), comptime Target: type, name: [:0]const u8) ?Target {
        const proc = GetProcAddress(self.handle, name.ptr) orelse return null;
        return @ptrCast(proc);
    }
} else std.DynLib;

/// Открытая теневая копия DLL на сущности пакета.
pub const DynLibComp = struct {
    pub const Self = @This();

    lib: NativeLib,
    source_path: []const u8,
    shadow_path: []const u8,
    generation: u32,
    schedule_fn: ?ScheduleFn,
    init_fn: InitFn,
    reload_fn: ?ReloadFn,
    deinit_fn: ?DeinitFn,

    /// Закрывает DLL и удаляет теневую копию с диска.
    pub fn deinit(self: *Self, gpa: Allocator, io: Io) void {
        self.lib.close();
        if (self.shadow_path.len != 0) {
            Io.Dir.cwd().deleteFile(io, self.shadow_path) catch {};
            gpa.free(self.shadow_path);
        }
        if (self.source_path.len != 0) {
            gpa.free(self.source_path);
        }
        self.shadow_path = "";
        self.source_path = "";
    }
};

/// Формирует путь теневой копии `<stem>.hot.<gen><ext>`.
pub fn formatShadowPath(gpa: Allocator, original_path: []const u8, generation: u32) Allocator.Error![]u8 {
    const ext = std.fs.path.extension(original_path);
    const stem = original_path[0 .. original_path.len - ext.len];
    return std.fmt.allocPrint(gpa, "{s}.hot.{d}{s}", .{ stem, generation, ext });
}

/// Загружает DLL-пакет, читает паспорт/импорты/экспорты и создаёт сущность.
pub fn loadDynPackage(
    world: *World,
    gpa: Allocator,
    io: Io,
    dll_path: []const u8,
    generation: u32,
    max_imports: usize,
    max_exports: usize,
) !EntityID {
    var req_buf = [_]sdk.RequireEntry{.empty} ** MAX_REQUIRES;
    return loadDynPackageWithRequires(world, gpa, io, dll_path, generation, &req_buf, max_imports, max_exports);
}

/// Загружает DLL-пакет и заполняет `req_buf` его `requires`.
pub fn loadDynPackageWithRequires(
    world: *World,
    gpa: Allocator,
    io: Io,
    dll_path: []const u8,
    generation: u32,
    req_buf: []sdk.RequireEntry,
    max_imports: usize,
    max_exports: usize,
) !EntityID {
    const shadow_path = try formatShadowPath(gpa, dll_path, generation);
    errdefer gpa.free(shadow_path);

    const cwd = Io.Dir.cwd();
    cwd.copyFile(dll_path, cwd, shadow_path, io, .{}) catch return error.CopyFailed;
    errdefer cwd.deleteFile(io, shadow_path) catch {};

    var lib = try NativeLib.open(shadow_path);
    errdefer lib.close();

    const describe_fn = lib.lookup(DescribeFn, "package") orelse return error.MissingPackageExport;
    const init_fn = lib.lookup(InitFn, "init") orelse return error.MissingSymbol;

    const raw_imports = try gpa.alloc(sdk.ServiceEntry, max_imports);
    defer gpa.free(raw_imports);
    @memset(raw_imports, .empty);

    const raw_exports = try gpa.alloc(sdk.ServiceEntry, max_exports);
    defer gpa.free(raw_exports);
    @memset(raw_exports, .empty);

    @memset(req_buf, .empty);

    var info: sdk.PackageInfo = .empty;
    var requires_out: sdk.RequiresOut = .sliceOf(req_buf);
    var imports_out: sdk.ImportsOut = .sliceOf(raw_imports);
    var exports_out: sdk.ExportsOut = .sliceOf(raw_exports);
    if (!describe_fn(&info, &requires_out, &imports_out, &exports_out)) {
        return error.PackageDescribeFailed;
    }

    const import_names = try collectExportNames(gpa, raw_imports);
    defer gpa.free(import_names);

    const import_flags = try collectImportOptional(gpa, raw_imports);
    defer gpa.free(import_flags);

    const export_names = try collectExportNames(gpa, raw_exports);
    defer gpa.free(export_names);

    const entity = try mod.createPackage(world, gpa, .{
        .name = info.name.atSlice(),
        .import_names = import_names,
        .import_optional = import_flags,
        .export_names = export_names,
        .lifecycle = .{ .init = noopInit },
    });
    errdefer mod.destroyPackage(world, gpa, entity) catch {};

    const source_path = try gpa.dupe(u8, dll_path);
    errdefer gpa.free(source_path);

    const dyn_id = try world.register(gpa, DynLibComp);
    try world.addComponent(gpa, entity, dyn_id, DynLibComp{
        .lib = lib,
        .source_path = source_path,
        .shadow_path = shadow_path,
        .generation = generation,
        .schedule_fn = lib.lookup(ScheduleFn, "schedule"),
        .init_fn = init_fn,
        .reload_fn = lib.lookup(ReloadFn, "reload"),
        .deinit_fn = lib.lookup(DeinitFn, "deinit"),
    });
    return entity;
}

/// Загружает пакет и все его `requires` (без запуска `init`).
pub fn loadDynPackageGraph(
    world: *World,
    gpa: Allocator,
    io: Io,
    dll_path: []const u8,
    generation: u32,
    max_imports: usize,
    max_exports: usize,
    loaded: *std.ArrayListUnmanaged(EntityID),
) !EntityID {
    var req_buf = [_]sdk.RequireEntry{.empty} ** MAX_REQUIRES;
    const entity = try loadDynPackageWithRequires(
        world,
        gpa,
        io,
        dll_path,
        generation,
        &req_buf,
        max_imports,
        max_exports,
    );
    try loaded.append(gpa, entity);

    for (req_buf) |req| {
        const req_name = req.name.atSlice();
        if (req_name.len == 0) break;

        if (mod.findPackageByName(world, req_name) != null) continue;

        const req_path = req.path.atSlice();
        if (req_path.len == 0) return error.MissingRequiredPackage;

        const dep = try loadDynPackageGraph(
            world,
            gpa,
            io,
            req_path,
            generation,
            max_imports,
            max_exports,
            loaded,
        );
        const found = mod.findPackageByName(world, req_name) orelse return error.RequiredPackageNameMismatch;
        if (!found.eql(dep)) return error.RequiredPackageNameMismatch;
    }
    return entity;
}

fn collectImportOptional(gpa: Allocator, entries: []const sdk.ServiceEntry) Allocator.Error![]bool {
    var flags: std.ArrayListUnmanaged(bool) = .empty;
    errdefer flags.deinit(gpa);
    for (entries) |entry| {
        if (entry.name.atSlice().len != 0) try flags.append(gpa, entry.optional);
    }
    return flags.toOwnedSlice(gpa);
}

fn noopInit(_: []const NamedService, _: []NamedService) bool {
    return true;
}

fn collectExportNames(gpa: Allocator, entries: []const sdk.ServiceEntry) Allocator.Error![]const []const u8 {
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer names.deinit(gpa);
    for (entries) |entry| {
        const slice = entry.name.atSlice();
        if (slice.len != 0) try names.append(gpa, slice);
    }
    return names.toOwnedSlice(gpa);
}

/// Разрешает импорты пакета из встроенных сервисов и экспортов мира.
pub fn resolveDynImports(world: *World, self_entity: EntityID, imports: []NamedService, builtins: []const NamedService) !void {
    _ = self_entity;
    for (imports) |*req| {
        var found: ?mod.ServiceHandle = findBuiltin(builtins, req.name);
        if (found == null) {
            if (mod.findExport(world, req.name)) |handle| {
                found = handle;
            }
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

/// Разрешает импорты, запускает DLL и сохраняет `exports`.
pub fn startDynPackage(world: *World, gpa: Allocator, entity: EntityID, builtins: []const NamedService) !void {
    const pkg = getComp(world, PackageComp, entity) orelse return error.PackageNotFound;
    const dyn = getComp(world, DynLibComp, entity) orelse return error.DynLibNotFound;
    if (pkg.active) return;

    try resolveDynImports(world, entity, pkg.imports, builtins);

    const raw_imp = try packServices(gpa, pkg.imports);
    defer gpa.free(raw_imp);
    const raw_exp = try packServices(gpa, pkg.exports);
    defer gpa.free(raw_exp);

    const imp_in: sdk.ImportsOut = .sliceOf(raw_imp);
    var exp_out: sdk.ExportsOut = .sliceOf(raw_exp);
    if (!dyn.init_fn(&imp_in, &exp_out)) return error.PackageInitFailed;

    unpackHandles(raw_exp, pkg.exports);
    pkg.active = true;
}

/// Вызывает `deinit` DLL с импортами, чистит сущность и удаляет тень.
pub fn unloadDynPackage(world: *World, gpa: Allocator, io: Io, entity: EntityID, builtins: []const NamedService) !void {
    if (getComp(world, PackageComp, entity)) |pkg| {
        if (pkg.active) {
            resolveDynImports(world, entity, pkg.imports, builtins) catch {};
            if (getComp(world, DynLibComp, entity)) |dyn| {
                if (dyn.deinit_fn) |deinit_fn| {
                    const raw_imp = try packServices(gpa, pkg.imports);
                    defer gpa.free(raw_imp);
                    const raw_exp = try packServices(gpa, pkg.exports);
                    defer gpa.free(raw_exp);
                    const imp_in: sdk.ImportsOut = .sliceOf(raw_imp);
                    var exp_out: sdk.ExportsOut = .sliceOf(raw_exp);
                    deinit_fn(&imp_in, &exp_out);
                    unpackHandles(raw_exp, pkg.exports);
                }
            }
            pkg.active = false;
        }
    }

    if (getComp(world, DynLibComp, entity)) |dyn| {
        dyn.deinit(gpa, io);
    }
    try mod.destroyPackage(world, gpa, entity);
}

/// Перезагружает пакет со следующим `generation` по его `source_path`.
pub fn reloadDynPackageNext(
    world: *World,
    gpa: Allocator,
    io: Io,
    entity: EntityID,
    builtins: []const NamedService,
) !DynLibComp {
    const dyn = getComp(world, DynLibComp, entity) orelse return error.DynLibNotFound;
    const next_gen = dyn.generation + 1;
    var prev = try reloadDynPackage(world, gpa, io, entity, dyn.source_path, next_gen, builtins);
    dyn.source_path = prev.source_path;
    dyn.generation = next_gen;
    prev.source_path = "";
    return prev;
}

/// Открывает `generation`, зовёт `reload` с импортами и отдаёт старую DLL.
pub fn reloadDynPackage(
    world: *World,
    gpa: Allocator,
    io: Io,
    entity: EntityID,
    original_path: []const u8,
    generation: u32,
    builtins: []const NamedService,
) !DynLibComp {
    const pkg = getComp(world, PackageComp, entity) orelse return error.PackageNotFound;
    const dyn = getComp(world, DynLibComp, entity) orelse return error.DynLibNotFound;
    if (!pkg.active) return error.PackageNotActive;

    try resolveDynImports(world, entity, pkg.imports, builtins);

    const shadow = try formatShadowPath(gpa, original_path, generation);
    errdefer gpa.free(shadow);

    const cwd = Io.Dir.cwd();
    cwd.copyFile(original_path, cwd, shadow, io, .{}) catch return error.CopyFailed;
    errdefer cwd.deleteFile(io, shadow) catch {};

    var next_lib = try NativeLib.open(shadow);
    errdefer next_lib.close();

    const next_init = next_lib.lookup(InitFn, "init") orelse return error.MissingSymbol;
    const next_reload = next_lib.lookup(ReloadFn, "reload");

    const raw_imp = try packServices(gpa, pkg.imports);
    defer gpa.free(raw_imp);
    const raw_exp = try packServices(gpa, pkg.exports);
    defer gpa.free(raw_exp);

    const imp_in: sdk.ImportsOut = .sliceOf(raw_imp);
    var exp_out: sdk.ExportsOut = .sliceOf(raw_exp);
    if (next_reload) |reload_fn| {
        if (!reload_fn(&imp_in, &exp_out)) return error.PackageReloadFailed;
    }

    unpackHandles(raw_exp, pkg.exports);

    const prev_dyn = dyn.*;
    dyn.* = .{
        .lib = next_lib,
        .source_path = "",
        .shadow_path = shadow,
        .generation = generation,
        .schedule_fn = next_lib.lookup(ScheduleFn, "schedule"),
        .init_fn = next_init,
        .reload_fn = next_reload,
        .deinit_fn = next_lib.lookup(DeinitFn, "deinit"),
    };
    return prev_dyn;
}

/// Перепривязывает импорты у активных пакетов, если появился `.opt(...)`-сервис.
pub fn refreshOptionalImports(
    world: *World,
    gpa: Allocator,
    builtins: []const NamedService,
) !void {
    const pkg_id = world.registry.getIdByName(@typeName(PackageComp)) orelse return;
    const dyn_id = world.registry.getIdByName(@typeName(DynLibComp)) orelse return;

    for (world.archetypes.getArchetypesWith(pkg_id)) |arch_idx| {
        const arch = world.archetypes.get(arch_idx);
        var row: usize = 0;
        while (row != arch.rowCount()) : (row += 1) {
            const entity = arch.entities.getPtr(row).*;
            const pkg = world.getComponent(PackageComp, entity, pkg_id) orelse continue;
            if (!pkg.active) continue;
            if (!hasNewlyAvailableOptional(world, pkg, builtins)) continue;

            const dyn = world.getComponent(DynLibComp, entity, dyn_id) orelse continue;
            try reapplyPackageImports(world, gpa, entity, pkg, dyn, builtins);
        }
    }
}

/// Перепривязывает импорты у активных пакетов, зависящих от экспортов `provider`.
pub fn refreshDependentImports(
    world: *World,
    gpa: Allocator,
    provider: EntityID,
    builtins: []const NamedService,
) !void {
    const pkg_id = world.registry.getIdByName(@typeName(PackageComp)) orelse return;
    const dyn_id = world.registry.getIdByName(@typeName(DynLibComp)) orelse return;
    const source = world.getComponent(PackageComp, provider, pkg_id) orelse return;
    if (source.exports.len == 0) return;

    for (world.archetypes.getArchetypesWith(pkg_id)) |arch_idx| {
        const arch = world.archetypes.get(arch_idx);
        var row: usize = 0;
        while (row != arch.rowCount()) : (row += 1) {
            const entity = arch.entities.getPtr(row).*;
            if (entity.eql(provider)) continue;
            const pkg = world.getComponent(PackageComp, entity, pkg_id) orelse continue;
            if (!pkg.active) continue;
            if (!importsAnyExport(pkg, source.exports)) continue;

            const dyn = world.getComponent(DynLibComp, entity, dyn_id) orelse continue;
            try reapplyPackageImports(world, gpa, entity, pkg, dyn, builtins);
        }
    }
}

fn reapplyPackageImports(
    world: *World,
    gpa: Allocator,
    entity: EntityID,
    pkg: *PackageComp,
    dyn: *const DynLibComp,
    builtins: []const NamedService,
) !void {
    try resolveDynImports(world, entity, pkg.imports, builtins);

    const imp_buf = try packServices(gpa, pkg.imports);
    defer gpa.free(imp_buf);
    const exp_buf = try packServices(gpa, pkg.exports);
    defer gpa.free(exp_buf);

    var imp_view: sdk.ImportsOut = .sliceOf(imp_buf);
    var exp_view: sdk.ExportsOut = .sliceOf(exp_buf);
    if (dyn.reload_fn) |reload_fn| {
        if (!reload_fn(&imp_view, &exp_view)) return error.PackageReloadFailed;
    }
    unpackHandles(exp_buf, pkg.exports);
}

fn importsAnyExport(pkg: *const PackageComp, exports: []const NamedService) bool {
    for (pkg.imports) |req| {
        for (exports) |exp| {
            if (std.mem.eql(u8, req.name, exp.name)) return true;
        }
    }
    return false;
}

fn getComp(world: *World, comptime Target: type, entity: EntityID) ?*Target {
    const comp_id = world.registry.getIdByName(@typeName(Target)) orelse return null;
    return world.getComponent(Target, entity, comp_id);
}

fn packServices(gpa: Allocator, slots: []const NamedService) Allocator.Error![]sdk.ServiceEntry {
    const raw = try gpa.alloc(sdk.ServiceEntry, slots.len);
    for (slots, 0..) |slot, i| {
        raw[i] = .{
            .name = .sliceOf(slot.name),
            .ctx = slot.handle.ctx,
            .vtable = slot.handle.vtable,
            .optional = slot.optional,
        };
    }
    return raw;
}

fn unpackHandles(raw: []const sdk.ServiceEntry, slots: []NamedService) void {
    for (raw, slots) |entry, *slot| {
        slot.handle = .{ .ctx = entry.ctx, .vtable = entry.vtable };
    }
}

fn hasNewlyAvailableOptional(world: *World, pkg: *const PackageComp, builtins: []const NamedService) bool {
    for (pkg.imports) |req| {
        if (!req.optional or req.handle.vtable != null) continue;
        if (findBuiltin(builtins, req.name) != null) return true;
        if (mod.findExport(world, req.name) != null) return true;
    }
    return false;
}

fn findBuiltin(builtins: []const NamedService, name: []const u8) ?mod.ServiceHandle {
    for (builtins) |srv| {
        if (std.mem.eql(u8, srv.name, name)) return srv.handle;
    }
    return null;
}

test "dynlib: formats shadow path and fails on missing library" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const shadow = try formatShadowPath(gpa, "zig-out/bin/game.dll", 3);
    defer gpa.free(shadow);
    try std.testing.expectEqualStrings("zig-out/bin/game.hot.3.dll", shadow);

    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    try std.testing.expectError(
        error.CopyFailed,
        loadDynPackage(&world, gpa, io, "missing_pkg_12345.dll", 0, 1, 1),
    );
}

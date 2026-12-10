const std = @import("std");
const mod = @import("root.zig");

const assert = std.debug.assert;

const SliceViewConst = mod.SliceViewConst;
const SliceViewMutable = mod.SliceViewMutable;

/// Семантическая версия пакета.
pub const Version = extern struct {
    major: u16,
    minor: u16,
    patch: u16,
};

/// Паспорт пакета, заполняемый в `export fn package(...)`.
pub const PackageInfo = extern struct {
    pub const Self = @This();

    name: SliceViewConst(u8),
    version: Version,

    /// Пустой паспорт пакета.
    pub const empty: Self = .{
        .name = .empty,
        .version = .{ .major = 0, .minor = 0, .patch = 0 },
    };

    /// Записывает паспорт пакета в буфер ядра.
    pub fn applyTo(self: Self, out: *Self) bool {
        if (self.name.len == 0) return false;
        out.* = self;
        return true;
    }
};

/// C-ABI слот импортируемого или экспортируемого сервиса.
pub const ServiceEntry = extern struct {
    pub const Self = @This();

    name: SliceViewConst(u8),
    ctx: ?*anyopaque,
    vtable: ?*const anyopaque,
    optional: bool,

    /// Пустой слот сервиса.
    pub const empty: Self = .{
        .name = .empty,
        .ctx = null,
        .vtable = null,
        .optional = false,
    };
};

/// Буфер записи импортов пакета.
pub const ImportsOut = SliceViewMutable(ServiceEntry);

/// Буфер записи экспортов пакета.
pub const ExportsOut = SliceViewMutable(ServiceEntry);

/// Декларация одного импорта в `ImportSchema`.
pub const ImportSpec = struct {
    name: []const u8,
    Api: type,
    optional: bool = false,

    /// Обязательный импорт `Api` под именем `name`.
    pub fn add(comptime name: []const u8, comptime Api: type) ImportSpec {
        return .{ .name = name, .Api = Api, .optional = false };
    }

    /// Опциональный импорт `Api` под именем `name`.
    pub fn opt(comptime name: []const u8, comptime Api: type) ImportSpec {
        return .{ .name = name, .Api = Api, .optional = true };
    }
};

/// Декларация одного экспорта в `ExportSchema`.
pub const ExportSpec = struct {
    name: []const u8,
    Api: type,

    /// Экспорт `Api` с именем `@typeName(Api)`.
    pub fn add(comptime Api: type) ExportSpec {
        return .{ .name = @typeName(Api), .Api = Api };
    }

    /// Экспорт `Api` с явным именем `name`.
    pub fn named(comptime name: []const u8, comptime Api: type) ExportSpec {
        return .{ .name = name, .Api = Api };
    }
};

/// Схема импортов пакета с C-ABI `View`.
pub fn ImportSchema(comptime specs: []const ImportSpec) type {
    return struct {
        /// Типизированный доступ к разрешённым импортам.
        pub const View = extern struct {
            ptr: [*]const ServiceEntry,
            len: usize,

            /// Возвращает обязательный импорт по имени и типу.
            pub fn get(self: View, comptime name: []const u8, comptime Api: type) Api {
                const idx = comptime findImportIndex(specs, name, Api, false);
                assert(idx < self.len);
                const entry = self.ptr[idx];
                assert(entry.vtable != null);
                return unpackApi(Api, entry);
            }

            /// Возвращает опциональный импорт или `null`.
            pub fn getOptional(self: View, comptime name: []const u8, comptime Api: type) ?Api {
                const idx = comptime findImportIndex(specs, name, Api, true);
                assert(idx < self.len);
                const entry = self.ptr[idx];
                if (entry.vtable == null) return null;
                return unpackApi(Api, entry);
            }
        };

        /// Записывает схему импортов в буфер ядра.
        pub fn applyTo(out: *ImportsOut) bool {
            const slice = out.atSlice();
            if (slice.len < specs.len) return false;
            inline for (specs, 0..) |spec, i| {
                slice[i] = .{
                    .name = .sliceOf(spec.name),
                    .ctx = null,
                    .vtable = null,
                    .optional = spec.optional,
                };
            }
            return true;
        }
    };
}

/// Схема экспортов пакета с C-ABI `View`.
pub fn ExportSchema(comptime specs: []const ExportSpec) type {
    return struct {
        /// Дескриптор одного слота экспорта.
        pub fn Entry(comptime Api: type) type {
            _ = Api;
            return struct {
                raw: *ServiceEntry,

                /// Читает `ctx` как `*State` или возвращает `null`.
                pub fn getCtx(self: @This(), comptime State: type) ?*State {
                    const ptr = self.raw.ctx orelse return null;
                    return @ptrCast(@alignCast(ptr));
                }

                /// Записывает `ctx` в слот экспорта.
                pub fn setCtx(self: @This(), ptr: ?*anyopaque) void {
                    self.raw.ctx = ptr;
                }

                /// Записывает `vtable` в слот экспорта.
                pub fn setVTable(self: @This(), vt: *const anyopaque) void {
                    self.raw.vtable = vt;
                }
            };
        }

        /// Типизированный доступ к слотам экспортов.
        pub const View = extern struct {
            ptr: [*]ServiceEntry,
            len: usize,

            /// Возвращает обёртку слота для типа `Api`.
            pub fn entry(self: View, comptime Api: type) Entry(Api) {
                const idx = comptime findExportIndex(specs, Api);
                assert(idx < self.len);
                return .{ .raw = &self.ptr[idx] };
            }
        };

        /// Записывает схему экспортов в буфер ядра.
        pub fn applyTo(out: *ExportsOut) bool {
            const slice = out.atSlice();
            if (slice.len < specs.len) return false;
            inline for (specs, 0..) |spec, i| {
                slice[i] = .{
                    .name = .sliceOf(spec.name),
                    .ctx = null,
                    .vtable = null,
                    .optional = false,
                };
            }
            return true;
        }
    };
}

/// Декларация требуемого пакета в `RequireSchema`.
pub const RequireSpec = struct {
    name: []const u8,
    path: []const u8 = "",
};

/// C-ABI запись требуемого пакета.
pub const RequireEntry = extern struct {
    pub const Self = @This();

    name: SliceViewConst(u8),
    path: SliceViewConst(u8),

    pub const empty: Self = .{
        .name = .empty,
        .path = .empty,
    };
};

pub const RequiresOut = SliceViewMutable(RequireEntry);

/// Схема пакетных зависимостей для `export fn package(...)`.
pub fn RequireSchema(comptime specs: []const RequireSpec) type {
    return struct {
        pub fn applyTo(out: *RequiresOut) bool {
            const slice = out.atSlice();
            if (slice.len < specs.len) return false;
            inline for (specs, 0..) |spec, i| {
                slice[i] = .{
                    .name = .sliceOf(spec.name),
                    .path = .sliceOf(spec.path),
                };
            }
            return true;
        }
    };
}

fn findImportIndex(comptime specs: []const ImportSpec, comptime name: []const u8, comptime Api: type, comptime want_opt: bool) usize {
    inline for (specs, 0..) |spec, i| {
        if (std.mem.eql(u8, spec.name, name)) {
            if (spec.Api != Api) @compileError("ImportSchema: Api mismatch for " ++ name);
            if (spec.optional != want_opt) @compileError("ImportSchema: optionality mismatch for " ++ name);
            return i;
        }
    }
    @compileError("ImportSchema: unknown import " ++ name);
}

fn findExportIndex(comptime specs: []const ExportSpec, comptime Api: type) usize {
    inline for (specs, 0..) |spec, i| {
        if (spec.Api == Api) return i;
    }
    @compileError("ExportSchema: unknown export " ++ @typeName(Api));
}

fn unpackApi(comptime Api: type, entry: ServiceEntry) Api {
    const VTablePtr = @FieldType(Api, "vtable");
    return .{
        .ctx = entry.ctx,
        .vtable = @as(VTablePtr, @ptrCast(@alignCast(entry.vtable.?))),
    };
}

test "package_schema: applies imports/exports and updates ctx + vtable" {
    const FakeState = struct { scale: f32 };
    const PhysicsApi = extern struct {
        ctx: ?*anyopaque,
        vtable: *const VTable,

        const VTable = extern struct {
            stepScale: *const fn (ctx: ?*anyopaque) callconv(.c) f32,
        };
    };

    const Helper = struct {
        const vt: PhysicsApi.VTable = .{ .stepScale = readScale };

        fn readScale(raw: ?*anyopaque) callconv(.c) f32 {
            const st: *const FakeState = @ptrCast(@alignCast(raw.?));
            return st.scale;
        }
    };

    const Imports = ImportSchema(&.{
        .add("physics", PhysicsApi),
        .opt("editor", PhysicsApi),
    });
    const Exports = ExportSchema(&.{
        .add(PhysicsApi),
    });

    var imp_buf = [_]ServiceEntry{.empty} ** 2;
    var exp_buf = [_]ServiceEntry{.empty} ** 1;
    var imp_out: ImportsOut = .sliceOf(&imp_buf);
    var exp_out: ExportsOut = .sliceOf(&exp_buf);

    try std.testing.expect(Imports.applyTo(&imp_out));
    try std.testing.expect(Exports.applyTo(&exp_out));
    try std.testing.expect(!imp_buf[0].optional);
    try std.testing.expect(imp_buf[1].optional);

    var state: FakeState = .{ .scale = 2.5 };
    const exp_view: Exports.View = .{ .ptr = &exp_buf, .len = exp_buf.len };
    const slot = exp_view.entry(PhysicsApi);
    if (slot.getCtx(FakeState) == null) slot.setCtx(&state);
    slot.setVTable(&Helper.vt);

    imp_buf[0].ctx = exp_buf[0].ctx;
    imp_buf[0].vtable = exp_buf[0].vtable;

    const imp_view: Imports.View = .{ .ptr = &imp_buf, .len = imp_buf.len };
    const api = imp_view.get("physics", PhysicsApi);
    try std.testing.expectEqual(@as(f32, 2.5), api.vtable.stepScale(api.ctx));
    try std.testing.expectEqual(@as(?PhysicsApi, null), imp_view.getOptional("editor", PhysicsApi));
}

const std = @import("std");
const mod = @import("root.zig");

const Layout = mod.Layout;
const SliceViewConst = mod.SliceViewConst;
const SliceViewMutable = mod.SliceViewMutable;

/// Привязка системы к потоку исполнения.
pub const SystemAffinity = enum(u8) {
    any = 0,
    main_thread = 1,
    fixed_worker = 2,
};

/// C-ABI описание фазы, отдаваемое пакетом.
pub const PhaseEntry = extern struct {
    pub const Self = @This();

    name: SliceViewConst(u8),
    order: i32,
    after_phase: SliceViewConst(u8),
    needs_barrier: bool,
    /// Фиксированная частота обновления в Гц (0 = переменная фаза, выполняется раз в кадр).
    fixed_hz: f32,

    /// Пустое описание фазы.
    pub const empty: Self = .{
        .name = .empty,
        .order = 0,
        .after_phase = .empty,
        .needs_barrier = false,
        .fixed_hz = 0,
    };
};

/// Буфер записи фаз пакета.
pub const PhasesOut = SliceViewMutable(PhaseEntry);

/// Настройки фазы в `PhaseSchema`.
pub const PhaseOpts = struct {
    order: i32 = 0,
    after: []const u8 = "",
    needs_barrier: bool = false,
    /// Фиксированная частота обновления в Гц (0 = переменная фаза, выполняется раз в кадр).
    fixed_hz: f32 = 0,
};

/// Декларация одной фазы.
pub const PhaseSpec = struct {
    name: []const u8,
    opts: PhaseOpts = .{},

    /// Добавляет фазу `name` с настройками `opts`.
    pub fn add(comptime name: []const u8, comptime opts: PhaseOpts) PhaseSpec {
        return .{ .name = name, .opts = opts };
    }
};

/// Схема фаз пакета.
pub fn PhaseSchema(comptime specs: []const PhaseSpec) type {
    return struct {
        /// Записывает фазы в буфер ядра.
        pub fn applyTo(out: *PhasesOut) bool {
            const slice = out.atSlice();
            if (slice.len < specs.len) return false;
            inline for (specs, 0..) |spec, i| {
                slice[i] = .{
                    .name = .sliceOf(spec.name),
                    .order = spec.opts.order,
                    .after_phase = .sliceOf(spec.opts.after),
                    .needs_barrier = spec.opts.needs_barrier,
                    .fixed_hz = spec.opts.fixed_hz,
                };
            }
            return true;
        }
    };
}

/// Вид ограничения в `QuerySchema`.
pub const QueryTermKind = enum(u8) {
    read = 0,
    write = 1,
    with = 2,
    without = 3,
};

/// C-ABI элемент запроса по компоненту.
pub const QueryTerm = extern struct {
    name: SliceViewConst(u8),
    layout: Layout,
    kind: QueryTermKind,

    /// Компонент на чтение.
    pub fn read(comptime Target: type) QueryTerm {
        return .{ .name = .sliceOf(@typeName(Target)), .layout = .from(Target), .kind = .read };
    }

    /// Компонент на запись.
    pub fn write(comptime Target: type) QueryTerm {
        return .{ .name = .sliceOf(@typeName(Target)), .layout = .from(Target), .kind = .write };
    }

    /// Обязательное наличие компонента без чтения.
    pub fn with(comptime Target: type) QueryTerm {
        return .{ .name = .sliceOf(@typeName(Target)), .layout = .from(Target), .kind = .with };
    }

    /// Исключение сущностей с этим компонентом.
    pub fn without(comptime Target: type) QueryTerm {
        return .{ .name = .sliceOf(@typeName(Target)), .layout = .from(Target), .kind = .without };
    }
};

/// C-ABI коллбэк системы, принимающий `*const PageBatch`.
pub const QueryCallback = *const fn (batch: *const mod.PageBatch) callconv(.c) void;

/// Схема запроса компонентов для системы.
pub fn QuerySchema(comptime term_list: []const QueryTerm) type {
    return struct {
        /// Статический список ограничений запроса.
        pub const terms: []const QueryTerm = term_list;
        /// Типизированный вид страницы для аргумента системы.
        pub const View = mod.QueryView(term_list);
    };
}

/// C-ABI описание системы, отдаваемое пакетом.
pub const SystemEntry = extern struct {
    pub const Self = @This();

    name: SliceViewConst(u8),
    phase_name: SliceViewConst(u8),
    callback: QueryCallback,
    terms: SliceViewConst(QueryTerm),
    single_threaded: bool,
    affinity: SystemAffinity,
    worker_index: u16,

    /// Пустое описание системы.
    pub const empty: Self = .{
        .name = .empty,
        .phase_name = .empty,
        .callback = noopCallback,
        .terms = .empty,
        .single_threaded = false,
        .affinity = .any,
        .worker_index = 0,
    };

    fn noopCallback(_: *const mod.PageBatch) callconv(.c) void {}
};

/// Декларация одной системы.
pub const SystemSpec = struct {
    name: []const u8,
    phase_name: []const u8,
    callback: QueryCallback,
    terms: []const QueryTerm,
    opts: SystemOpts = .{},

    /// Добавляет систему с запросом `Query`.
    pub fn add(
        comptime name: []const u8,
        comptime phase_name: []const u8,
        comptime callback: anytype,
        comptime Query: type,
        comptime opts: SystemOpts,
    ) SystemSpec {
        const cb: QueryCallback = @ptrCast(&callback);
        return .{
            .name = name,
            .phase_name = phase_name,
            .callback = cb,
            .terms = Query.terms,
            .opts = opts,
        };
    }
};

/// Настройки системы в `SystemSchema`.
pub const SystemOpts = struct {
    single_threaded: bool = false,
    affinity: SystemAffinity = .any,
    worker_index: u16 = 0,
};
/// Буфер записи систем пакета.
pub const SystemsOut = SliceViewMutable(SystemEntry);

/// Схема систем пакета.
pub fn SystemSchema(comptime specs: []const SystemSpec) type {
    return struct {
        /// Записывает системы в буфер ядра.
        pub fn applyTo(out: *SystemsOut) bool {
            const slice = out.atSlice();
            if (slice.len < specs.len) return false;
            inline for (specs, 0..) |spec, i| {
                slice[i] = .{
                    .name = .sliceOf(spec.name),
                    .phase_name = .sliceOf(spec.phase_name),
                    .callback = spec.callback,
                    .terms = .sliceOf(spec.terms),
                    .single_threaded = spec.opts.single_threaded,
                    .affinity = spec.opts.affinity,
                    .worker_index = spec.opts.worker_index,
                };
            }
            return true;
        }
    };
}

test "schedule_schema: applies phases, systems, and query terms" {
    const Position = extern struct { x: f32, y: f32 };
    const Velocity = extern struct { vx: f32, vy: f32 };
    const Active = extern struct {};

    const Phases = PhaseSchema(&.{
        .add("physics.step", .{ .order = 10, .after = "Update", .needs_barrier = true }),
    });
    const MoveQuery = QuerySchema(&.{
        .write(Position),
        .read(Velocity),
        .with(Active),
    });
    const Callbacks = struct {
        fn integrate(_: MoveQuery.View) callconv(.c) void {}
    };
    const Systems = SystemSchema(&.{
        .add("physics.integrate", "physics.step", Callbacks.integrate, MoveQuery, .{}),
    });

    var phase_buf = [_]PhaseEntry{.empty} ** 1;
    var sys_buf = [_]SystemEntry{.empty} ** 1;
    var phases_out: PhasesOut = .sliceOf(&phase_buf);
    var systems_out: SystemsOut = .sliceOf(&sys_buf);

    try std.testing.expect(Phases.applyTo(&phases_out));
    try std.testing.expect(Systems.applyTo(&systems_out));

    try std.testing.expectEqualStrings("physics.step", phase_buf[0].name.atSlice());
    try std.testing.expectEqualStrings("Update", phase_buf[0].after_phase.atSlice());
    try std.testing.expect(phase_buf[0].needs_barrier);

    const terms = sys_buf[0].terms.atSlice();
    try std.testing.expectEqual(@as(usize, 3), terms.len);
    try std.testing.expectEqual(QueryTermKind.write, terms[0].kind);
    try std.testing.expectEqual(QueryTermKind.read, terms[1].kind);
    try std.testing.expectEqual(QueryTermKind.with, terms[2].kind);
}

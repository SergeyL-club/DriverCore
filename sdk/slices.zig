const std = @import("std");

const assert = std.debug.assert;

/// Режим изменяемости (мутабельности) данных в C-ABI представлениях.
pub const Mutability = enum(u8) {
    /// Данные доступны только на чтение (`*const T`, `[]const T`).
    constant = 0,
    /// Данные доступны на чтение и запись (`*T`, `[]T`).
    mutable = 1,
};

/// C-ABI совместимый аналог стандартного среза (`[]T` или `[]const T`).
///
/// Гарантирует фиксированную раскладку в памяти (`ptr` + `len`) при передаче \
/// данных между ядром DriverCore и динамическими плагинами.
pub fn SliceView(comptime Type: type, comptime mutability: Mutability) type {
    const is_mut = mutability == .mutable;

    return extern struct {
        pub const Self = @This();

        /// Тип указателя на один элемент (`*Type` или `*const Type`).
        pub const Pointer = if (is_mut) *Type else *const Type;
        /// Тип мульти-указателя на массив элементов (`[*]Type` или `[*]const Type`).
        pub const MultiplePointer = if (is_mut) [*]Type else [*]const Type;
        /// Соответствующий нативный срез Zig (`[]Type` или `[]const Type`).
        pub const SelfSlice = if (is_mut) []Type else []const Type;

        /// Указатель на первый элемент среза.
        ptr: MultiplePointer,
        /// Количество элементов в срезе.
        len: usize,

        /// Пустой неинициализированный срез.
        pub const empty: Self = .{
            .ptr = undefined,
            .len = 0,
        };

        /// Создаёт `SliceView` из нативного среза Zig.
        pub inline fn sliceOf(source: SelfSlice) Self {
            return .{ .ptr = source.ptr, .len = source.len };
        }

        /// Возвращает `true`, если срез не содержит элементов (`len == 0`).
        pub inline fn isEmpty(self: Self) bool {
            return self.len == 0;
        }

        /// Проверяет, указывают ли два среза на один и тот же адрес памяти.
        pub inline fn sharesMemory(self: Self, other: Self) bool {
            return self.ptr == other.ptr;
        }

        /// Преобразует C-ABI представление обратно в нативный срез Zig.
        pub inline fn atSlice(self: Self) SelfSlice {
            if (self.len == 0) return &.{};
            return self.ptr[0..self.len];
        }
    };
}

/// Мутабельный C-ABI совместимый срез элементов типа `Type`.
pub fn SliceViewMutable(comptime Type: type) type {
    return SliceView(Type, .mutable);
}

/// Константный C-ABI совместимый срез элементов типа `Type`.
pub fn SliceViewConst(comptime Type: type) type {
    return SliceView(Type, .constant);
}

/// Нетипизированное C-ABI представление массива с произвольным шагом (`stride`).
///
/// Позволяет системам ECS обходить как плотные колонки (SoA), так и \
/// чередующиеся структуры (AoS), сохраняя совместимость с SIMD.
pub fn SliceStrideView(comptime mutability: Mutability) type {
    const is_mut = mutability == .mutable;

    return extern struct {
        pub const Self = @This();

        /// Базовый байтовый срез (`SliceView(u8, mutability)`).
        pub const ByteSlice = SliceView(u8, mutability);

        /// Возвращает тип нативного среза Zig для целевого типа `Target`.
        pub fn Slice(comptime Target: type) type {
            return if (is_mut) []Target else []const Target;
        }

        /// Возвращает тип мульти-указателя Zig для целевого типа `Target`.
        pub fn SlicePointer(comptime Target: type) type {
            return if (is_mut) [*]Target else [*]const Target;
        }

        /// Безсостоянческий итератор по элементам с произвольным шагом `stride`.
        ///
        /// Использует внешний индекс вместо внутреннего курсора, чтобы \
        /// компилятор мог разворачивать циклы и применять SIMD.
        pub fn Iterator(comptime Target: type) type {
            return extern struct {
                pub const IteratorSelf = @This();

                /// Тип указателя на целевой элемент (`*Target` или `*const Target`).
                pub const ElementPtr = if (is_mut) *Target else *const Target;

                /// Сырой байтовый указатель на начало данных.
                ptr: ByteSlice.MultiplePointer,
                /// Шаг между элементами в байтах.
                stride: usize,
                /// Общее количество элементов для итерации.
                len: usize,

                /// Возвращает типизированный указатель на элемент с индексом `index`.
                pub inline fn peek(self: IteratorSelf, index: usize) ElementPtr {
                    assert(index < self.len);
                    const byte_offset = self.stride * index;
                    return @ptrCast(@alignCast(self.ptr + byte_offset));
                }
            };
        }

        /// Сырой байтовый срез данных (`len` задаёт число элементов, а не байт).
        slice: ByteSlice,
        /// Расстояние в байтах между началами соседних элементов.
        stride: usize,

        /// Пустой неинициализированный stride-срез.
        pub const empty: Self = .{
            .slice = .empty,
            .stride = 0,
        };

        /// Приводит начало буфера к типизированному мульти-указателю `[*]Target`.
        pub inline fn asPointer(self: Self, comptime Target: type) SlicePointer(Target) {
            return @as(SlicePointer(Target), @ptrCast(@alignCast(self.slice.ptr)));
        }

        /// Проверяет, лежат ли элементы в памяти плотно друг за другом.
        pub inline fn isSlice(self: Self, comptime Target: type) bool {
            return self.stride == @sizeOf(Target);
        }

        /// Возвращает прямой нативный срез, если данные лежат плотно.
        pub inline fn atSlice(self: Self, comptime Target: type) Slice(Target) {
            assert(self.isSlice(Target));
            if (self.slice.len == 0) return &.{};
            return self.asPointer(Target)[0..self.slice.len];
        }

        /// Создаёт итератор для обхода элементов с шагом `stride > @sizeOf(Target)`.
        pub inline fn iterator(self: Self, comptime Target: type) Iterator(Target) {
            assert(self.stride > @sizeOf(Target));
            return .{ .ptr = self.slice.ptr, .stride = self.stride, .len = self.slice.len };
        }
    };
}

/// Мутабельное представление массива с произвольным шагом (`stride`).
pub const SliceStrideViewMutable = SliceStrideView(.mutable);

/// Константное представление массива с произвольным шагом (`stride`).
pub const SliceStrideViewConst = SliceStrideView(.constant);

test "ISliceView: slice conversion, empty check, and memory sharing" {
    var data = [_]u32{ 10, 20, 30 };
    const view: SliceViewMutable(u32) = .sliceOf(&data);

    try std.testing.expect(!view.isEmpty());
    try std.testing.expectEqual(@as(usize, 3), view.len);
    try std.testing.expect(view.sharesMemory(view));

    view.atSlice()[1] = 99;
    try std.testing.expectEqual(@as(u32, 99), data[1]);

    const const_view: SliceViewConst(u32) = .sliceOf(&data);
    try std.testing.expectEqual(@as(u32, 99), const_view.atSlice()[1]);

    const empty_view: SliceViewConst(u32) = .empty;
    try std.testing.expect(empty_view.isEmpty());
    try std.testing.expectEqual(@as(usize, 0), empty_view.atSlice().len);
}

test "ISliceStrideView: dense slice mode vs strided iterator mode" {
    const Pos = extern struct { x: f32, y: f32 };
    const EntityAoS = extern struct {
        pos: Pos,
        health: u64,
    };

    // 1. Плотный массив (SoA)
    var dense = [_]Pos{
        .{ .x = 1.0, .y = 2.0 },
        .{ .x = 3.0, .y = 4.0 },
    };
    const dense_view: SliceStrideViewMutable = .{
        .slice = .{ .ptr = @ptrCast(&dense), .len = dense.len },
        .stride = @sizeOf(Pos),
    };

    try std.testing.expect(dense_view.isSlice(Pos));
    const slice = dense_view.atSlice(Pos);
    slice[0].x = 10.0;
    try std.testing.expectEqual(@as(f32, 10.0), dense[0].x);

    // 2. Разреженный массив с шагом (AoS)
    var aos = [_]EntityAoS{
        .{ .pos = .{ .x = 5.0, .y = 6.0 }, .health = 100 },
        .{ .pos = .{ .x = 7.0, .y = 8.0 }, .health = 200 },
    };
    const strided_view: SliceStrideViewMutable = .{
        .slice = .{ .ptr = @ptrCast(&aos), .len = aos.len },
        .stride = @sizeOf(EntityAoS),
    };

    try std.testing.expect(!strided_view.isSlice(Pos));
    const it = strided_view.iterator(Pos);
    var i: usize = 0;
    while (i < it.len) : (i += 1) {
        it.peek(i).x += 1.0;
    }

    try std.testing.expectEqual(@as(f32, 6.0), aos[0].pos.x);
    try std.testing.expectEqual(@as(f32, 8.0), aos[1].pos.x);
}

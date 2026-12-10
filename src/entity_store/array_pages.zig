const std = @import("std");
const sdk = @import("sdk");
const mod = @import("root.zig");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const Layout = sdk.Layout;

const DynamicArrayPages = mod.DynamicArrayPages;

/// Типизированная обёртка над `DynamicArrayPages`.
pub fn ArrayPages(comptime Element: type) type {
    return struct {
        pub const Self = @This();

        pub const ErrorGrow = DynamicArrayPages.ErrorGrow;
        pub const ErrorAppend = DynamicArrayPages.ErrorAppend;
        pub const Error = DynamicArrayPages.Error;

        pub const layout: Layout = .from(Element);

        raw: DynamicArrayPages,

        /// Пустой массив без выделенной памяти.
        pub const empty: Self = .{
            .raw = .empty,
        };

        /// Создаёт массив со страницей `2^page_shift`.
        pub fn init(page_shift: u6) Self {
            return .{ .raw = .init(layout, page_shift) };
        }

        /// Освобождает страницы и сбрасывает массив.
        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.raw.deinit(gpa);
        }

        /// Возвращает число активных элементов.
        pub inline fn len(self: *const Self) usize {
            return self.raw.len;
        }

        /// Возвращает число страниц с элементами.
        pub inline fn activePageCount(self: *const Self) usize {
            return self.raw.activePageCount();
        }

        /// Гарантирует ёмкость под `min_capacity` элементов.
        pub fn grow(self: *Self, gpa: Allocator, min_capacity: usize) ErrorGrow!void {
            try self.raw.grow(gpa, min_capacity);
        }

        /// Добавляет `item` и возвращает стабильный указатель.
        pub fn append(self: *Self, gpa: Allocator, item: Element) ErrorAppend!*Element {
            const dst = try self.raw.addOneRaw(gpa);
            const ptr: *Element = @ptrCast(@alignCast(dst));
            ptr.* = item;
            return ptr;
        }

        /// Возвращает указатель на элемент `index`.
        pub inline fn getPtr(self: *const Self, index: usize) *Element {
            return @ptrCast(@alignCast(self.raw.getRawPtr(index)));
        }

        /// Удаляет `index` за O(1) с переносом последнего.
        pub fn swapRemove(self: *Self, index: usize) void {
            self.raw.swapRemove(index);
        }

        /// Возвращает плотный срез страницы `page_idx`.
        pub fn pageSlice(self: *Self, page_idx: usize) []Element {
            const view = self.raw.pageView(page_idx);
            assert(view.stride == @sizeOf(Element));
            if (view.len == 0) return &.{};
            const ptr: [*]Element = @ptrCast(@alignCast(view.ptr));
            return ptr[0..view.len];
        }
    };
}

test "ArrayPages: stable pointers, slices, and swapRemove" {
    const Body = struct {
        vec: @Vector(4, f32),
        id: u32,
    };

    const gpa = std.testing.allocator;
    var ap = ArrayPages(Body).init(2);
    defer ap.deinit(gpa);

    const first = try ap.append(gpa, .{ .vec = .{ 1, 2, 3, 4 }, .id = 10 });
    var i: u32 = 1;
    while (i < 6) : (i += 1) {
        _ = try ap.append(gpa, .{ .vec = .{ 0, 0, 0, 0 }, .id = 10 + i });
    }

    try std.testing.expectEqual(first, ap.getPtr(0));
    try std.testing.expectEqual(@as(usize, 2), ap.activePageCount());
    try std.testing.expectEqual(@as(usize, 2), ap.pageSlice(1).len);

    ap.swapRemove(1);
    try std.testing.expectEqual(@as(usize, 5), ap.len());
    try std.testing.expectEqual(@as(u32, 15), ap.getPtr(1).id);
}

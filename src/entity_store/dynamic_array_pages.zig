const std = @import("std");
const sdk = @import("sdk");

const assert = std.debug.assert;
const math = std.math;
const Alignment = std.mem.Alignment;
const Allocator = std.mem.Allocator;

const Layout = sdk.Layout;

const PAGE_MIN_ALIGN: usize = 64;

/// Сырой срез одной страницы с шагом элемента `stride`.
pub const PageView = struct {
    ptr: [*]u8,
    len: usize,
    stride: usize,
};

/// Нетипизированный постраничный массив со стабильными адресами.
pub const DynamicArrayPages = struct {
    pub const Self = @This();

    /// Ошибки роста буфера страниц.
    pub const ErrorGrow = Allocator.Error;

    /// Ошибки добавления элемента.
    pub const ErrorAppend = Allocator.Error;

    /// Общий набор ошибок `DynamicArrayPages`.
    pub const Error = ErrorGrow || ErrorAppend;

    pages: [][*]u8,
    page_count: usize,
    layout: Layout,
    len: usize,
    capacity: usize,
    page_shift: u6,
    page_mask: usize,

    /// Пустой массив без выделенной памяти.
    pub const empty: Self = .{
        .pages = &.{},
        .page_count = 0,
        .layout = .empty,
        .len = 0,
        .capacity = 0,
        .page_shift = 0,
        .page_mask = 0,
    };

    /// Создаёт массив для `layout` со страницей `2^page_shift`.
    pub fn init(layout: Layout, page_shift: u6) Self {
        assert(page_shift < @bitSizeOf(usize));
        assert(math.isPowerOfTwo(layout.alignment));
        const page_size = @as(usize, 1) << page_shift;
        return .{
            .pages = &.{},
            .page_count = 0,
            .layout = layout,
            .len = 0,
            .capacity = 0,
            .page_shift = page_shift,
            .page_mask = page_size - 1,
        };
    }

    /// Освобождает все страницы и директорию указателей.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        const elem_stride = self.layout.stride();
        if (elem_stride > 0) {
            const page_bytes = self.pageSize() * elem_stride;
            const align_obj = pageAlignment(self.layout);
            for (self.pages[0..self.page_count]) |page_ptr| {
                gpa.rawFree(page_ptr[0..page_bytes], align_obj, @returnAddress());
            }
        }
        if (self.pages.len > 0) gpa.free(self.pages);
        self.* = .empty;
    }

    /// Возвращает вместимость одной страницы в элементах.
    pub inline fn pageSize(self: *const Self) usize {
        return @as(usize, 1) << self.page_shift;
    }

    /// Возвращает число страниц, где есть хотя бы 1 элемент.
    pub inline fn activePageCount(self: *const Self) usize {
        if (self.len == 0) return 0;
        return ((self.len - 1) >> self.page_shift) + 1;
    }

    /// Гарантирует ёмкость минимум под `min_capacity` элементов.
    pub fn grow(self: *Self, gpa: Allocator, min_capacity: usize) ErrorGrow!void {
        if (min_capacity <= self.capacity) return;

        const elem_stride = self.layout.stride();
        if (elem_stride == 0) {
            self.capacity = min_capacity;
            return;
        }

        const page_size = self.pageSize();
        const needed_pages = (min_capacity + page_size - 1) >> self.page_shift;
        if (needed_pages > self.pages.len) {
            const new_dir_len = @max(needed_pages, @max(self.pages.len * 2, 4));
            self.pages = if (self.pages.len == 0)
                try gpa.alloc([*]u8, new_dir_len)
            else
                try gpa.realloc(self.pages, new_dir_len);
        }

        const page_bytes = math.mul(usize, page_size, elem_stride) catch return error.OutOfMemory;
        const align_obj = pageAlignment(self.layout);
        while (self.page_count < needed_pages) {
            const ptr = gpa.rawAlloc(page_bytes, align_obj, @returnAddress()) orelse return error.OutOfMemory;
            self.pages[self.page_count] = ptr;
            self.page_count += 1;
        }

        self.capacity = self.page_count * page_size;
    }

    /// Выделяет слот в конце и возвращает сырой указатель.
    pub fn addOneRaw(self: *Self, gpa: Allocator) ErrorAppend![*]u8 {
        const idx = self.len;
        if (idx == self.capacity) {
            try self.grow(gpa, idx + 1);
        }
        self.len += 1;
        return self.cellPtr(idx);
    }

    /// Копирует `layout.size` байт в конец и возвращает индекс.
    pub fn appendRaw(self: *Self, gpa: Allocator, raw: [*]const u8) ErrorAppend!usize {
        const idx = self.len;
        const dst = try self.addOneRaw(gpa);
        if (self.layout.size > 0) {
            @memcpy(dst[0..self.layout.size], raw[0..self.layout.size]);
        }
        return idx;
    }

    /// Возвращает сырой указатель на элемент `index`.
    pub inline fn getRawPtr(self: *const Self, index: usize) [*]u8 {
        assert(index < self.len);
        return self.cellPtr(index);
    }

    /// Удаляет элемент `index` за O(1), перенося последний.
    pub fn swapRemove(self: *Self, index: usize) void {
        assert(index < self.len);
        const last_idx = self.len - 1;
        if (index != last_idx and self.layout.size > 0) {
            const dst = self.cellPtr(index);
            const src = self.cellPtr(last_idx);
            @memcpy(dst[0..self.layout.size], src[0..self.layout.size]);
        }
        self.len = last_idx;
    }

    /// Освобождает пустые страницы в хвосте сверх текущего `len`.
    pub fn trimUnusedPages(self: *Self, gpa: Allocator) void {
        const elem_stride = self.layout.stride();
        if (elem_stride == 0) {
            self.capacity = self.len;
            return;
        }

        const keep_pages = self.activePageCount();
        if (keep_pages >= self.page_count) return;

        const page_bytes = self.pageSize() * elem_stride;
        const align_obj = pageAlignment(self.layout);
        for (self.pages[keep_pages..self.page_count]) |page_ptr| {
            gpa.rawFree(page_ptr[0..page_bytes], align_obj, @returnAddress());
        }
        self.page_count = keep_pages;
        self.capacity = keep_pages * self.pageSize();
    }

    /// Возвращает срез активной страницы `page_idx`.
    pub fn pageView(self: *const Self, page_idx: usize) PageView {
        const active = self.activePageCount();
        assert(page_idx < active);

        const page_size = self.pageSize();
        const is_last = page_idx + 1 == active;
        const rem = self.len & self.page_mask;
        const count = if (is_last and rem != 0) rem else page_size;
        const elem_stride = self.layout.stride();
        const ptr = if (elem_stride == 0) zstPtr(self.layout.alignment) else self.pages[page_idx];

        return .{ .ptr = ptr, .len = count, .stride = elem_stride };
    }

    inline fn cellPtr(self: *const Self, index: usize) [*]u8 {
        const elem_stride = self.layout.stride();
        if (elem_stride == 0) return zstPtr(self.layout.alignment);
        const page_idx = index >> self.page_shift;
        const offset = index & self.page_mask;
        return self.pages[page_idx] + offset * elem_stride;
    }
};

fn pageAlignment(layout: Layout) Alignment {
    return Alignment.fromByteUnits(@max(layout.alignment, PAGE_MIN_ALIGN));
}

fn zstPtr(alignment: usize) [*]u8 {
    return @ptrFromInt(@max(alignment, 1));
}

test "DynamicArrayPages: aligned stride, pointer stability, and pageView" {
    const Padded = extern struct {
        vec: @Vector(4, f32),
        flag: u8,
    };

    const gpa = std.testing.allocator;
    const layout: Layout = .from(Padded);
    var dap: DynamicArrayPages = .init(layout, 2);
    defer dap.deinit(gpa);

    const first_item: Padded = .{ .vec = .{ 1, 2, 3, 4 }, .flag = 1 };
    _ = try dap.appendRaw(gpa, @ptrCast(&first_item));
    const stable_ptr: *Padded = @ptrCast(@alignCast(dap.getRawPtr(0)));

    var i: u8 = 2;
    while (i <= 10) : (i += 1) {
        const item: Padded = .{ .vec = .{ @floatFromInt(i), 0, 0, 0 }, .flag = i };
        _ = try dap.appendRaw(gpa, @ptrCast(&item));
    }

    try std.testing.expectEqual(stable_ptr, @as(*Padded, @ptrCast(@alignCast(dap.getRawPtr(0)))));
    try std.testing.expectEqual(@as(u8, 1), stable_ptr.flag);

    var idx: usize = 0;
    while (idx < dap.len) : (idx += 1) {
        const ptr: *Padded = @ptrCast(@alignCast(dap.getRawPtr(idx)));
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(ptr) % 16);
        try std.testing.expectEqual(@as(u8, @intCast(idx + 1)), ptr.flag);
    }

    const view = dap.pageView(2);
    try std.testing.expectEqual(@as(usize, 2), view.len);
    try std.testing.expectEqual(layout.stride(), view.stride);
}

test "DynamicArrayPages: swapRemove, trimUnusedPages, and zero-sized layout" {
    const gpa = std.testing.allocator;
    var dap: DynamicArrayPages = .init(.from(u32), 2);
    defer dap.deinit(gpa);

    var i: u32 = 0;
    while (i < 10) : (i += 1) {
        _ = try dap.appendRaw(gpa, @ptrCast(&i));
    }
    try std.testing.expectEqual(@as(usize, 12), dap.capacity);

    dap.swapRemove(1);
    const moved: *u32 = @ptrCast(@alignCast(dap.getRawPtr(1)));
    try std.testing.expectEqual(@as(u32, 9), moved.*);

    dap.len = 2;
    dap.trimUnusedPages(gpa);
    try std.testing.expectEqual(@as(usize, 4), dap.capacity);
    try std.testing.expectEqual(@as(usize, 1), dap.page_count);

    var zst: DynamicArrayPages = .init(.from(struct {}), 3);
    defer zst.deinit(gpa);

    const dummy: [1]u8 = .{0};
    _ = try zst.appendRaw(gpa, &dummy);
    _ = try zst.appendRaw(gpa, &dummy);
    zst.swapRemove(0);
    try std.testing.expectEqual(@as(usize, 1), zst.len);
    try std.testing.expectEqual(@as(usize, 0), zst.pageView(0).stride);
}

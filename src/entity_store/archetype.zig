const std = @import("std");
const sdk = @import("sdk");
const mod = @import("root.zig");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const EntityID = sdk.EntityID;
const ComponentID = sdk.ComponentID;
const Layout = sdk.Layout;

const ArrayPages = mod.ArrayPages;
const DynamicArrayPages = mod.DynamicArrayPages;
const PageView = mod.PageView;

/// SoA-хранилище сущностей с одной сигнатурой компонентов.
pub const Archetype = struct {
    pub const Self = @This();

    /// Ошибки инициализации архетипа и колонок.
    pub const ErrorInit = Allocator.Error;

    /// Ошибки добавления строки сущности.
    pub const ErrorAddRow = Allocator.Error || error{NullComponentData};

    /// Общий набор ошибок `Archetype`.
    pub const Error = ErrorInit || ErrorAddRow;

    component_ids: []ComponentID,
    col_indices: []?usize,
    columns: []DynamicArrayPages,
    entities: ArrayPages(EntityID),
    tag_masks: ArrayPages(u64),
    add_edges: std.AutoHashMapUnmanaged(u64, usize),
    remove_edges: std.AutoHashMapUnmanaged(u64, usize),
    page_shift: u6,

    /// Пустой неинициализированный архетип.
    pub const empty: Self = .{
        .component_ids = &.{},
        .col_indices = &.{},
        .columns = &.{},
        .entities = .empty,
        .tag_masks = .empty,
        .add_edges = .empty,
        .remove_edges = .empty,
        .page_shift = 0,
    };

    /// Создаёт архетип по отсортированным ID и их `Layout`.
    pub fn init(gpa: Allocator, sorted_ids: []const ComponentID, layouts: []const Layout, page_shift: u6) ErrorInit!Self {
        assert(sorted_ids.len == layouts.len);

        const ids_copy = try gpa.dupe(ComponentID, sorted_ids);
        errdefer gpa.free(ids_copy);

        const col_map = try gpa.alloc(?usize, sorted_ids.len);
        errdefer gpa.free(col_map);

        var data_col_count: usize = 0;
        for (layouts, 0..) |layout, i| {
            if (layout.size > 0) {
                col_map[i] = data_col_count;
                data_col_count += 1;
            } else {
                col_map[i] = null;
            }
        }

        const cols = try gpa.alloc(DynamicArrayPages, data_col_count);
        errdefer gpa.free(cols);

        for (layouts, 0..) |layout, i| {
            if (col_map[i]) |col_idx| {
                cols[col_idx] = .init(layout, page_shift);
            }
        }

        return .{
            .component_ids = ids_copy,
            .col_indices = col_map,
            .columns = cols,
            .entities = .init(page_shift),
            .tag_masks = .init(page_shift),
            .add_edges = .empty,
            .remove_edges = .empty,
            .page_shift = page_shift,
        };
    }

    /// Освобождает колонки, массивы и кэш переходов.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        for (self.columns) |*col| col.deinit(gpa);
        if (self.columns.len > 0) gpa.free(self.columns);
        if (self.col_indices.len > 0) gpa.free(self.col_indices);
        if (self.component_ids.len > 0) gpa.free(self.component_ids);
        self.entities.deinit(gpa);
        self.tag_masks.deinit(gpa);
        self.add_edges.deinit(gpa);
        self.remove_edges.deinit(gpa);
        self.* = .empty;
    }

    /// Возвращает число живых строк в архетипе.
    pub inline fn rowCount(self: *const Self) usize {
        return self.entities.len();
    }

    /// Ищет позицию `comp_id` бинарным поиском.
    pub fn findComponentIndex(self: *const Self, comp_id: ComponentID) ?usize {
        var left: usize = 0;
        var right: usize = self.component_ids.len;
        while (left < right) {
            const mid = left + (right - left) / 2;
            const mid_id = self.component_ids[mid].id;
            if (mid_id == comp_id.id) return mid;
            if (mid_id < comp_id.id) {
                left = mid + 1;
            } else {
                right = mid;
            }
        }
        return null;
    }

    /// Проверяет наличие `comp_id` в сигнатуре архетипа.
    pub inline fn hasComponent(self: *const Self, comp_id: ComponentID) bool {
        return self.findComponentIndex(comp_id) != null;
    }

    /// Возвращает физическую колонку для `comp_id` или `null`.
    pub inline fn getColumn(self: *Self, comp_id: ComponentID) ?*DynamicArrayPages {
        const idx = self.findComponentIndex(comp_id) orelse return null;
        const col_idx = self.col_indices[idx] orelse return null;
        return &self.columns[col_idx];
    }

    /// Возвращает сырой указатель на компонент в строке.
    pub inline fn getRawComponent(self: *Self, comp_id: ComponentID, row_idx: usize) ?[*]u8 {
        const col = self.getColumn(comp_id) orelse return null;
        return col.getRawPtr(row_idx);
    }

    /// Возвращает маску тегов строки `row_idx`.
    pub inline fn getTagMask(self: *const Self, row_idx: usize) u64 {
        return self.tag_masks.getPtr(row_idx).*;
    }

    /// Устанавливает биты `mask` в строке `row_idx`.
    pub inline fn setTagMask(self: *Self, row_idx: usize, mask: u64) void {
        self.tag_masks.getPtr(row_idx).* |= mask;
    }

    /// Сбрасывает биты `mask` в строке `row_idx`.
    pub inline fn clearTagMask(self: *Self, row_idx: usize, mask: u64) void {
        self.tag_masks.getPtr(row_idx).* &= ~mask;
    }

    /// Проверяет, что все биты `mask` выставлены.
    pub inline fn hasTagMask(self: *const Self, row_idx: usize, mask: u64) bool {
        return (self.getTagMask(row_idx) & mask) == mask;
    }

    /// Добавляет строку сущности и возвращает её индекс.
    pub fn addRow(self: *Self, gpa: Allocator, entity: EntityID, initial_tag_mask: u64, raw_values: []const ?[*]const u8) ErrorAddRow!usize {
        assert(raw_values.len == self.component_ids.len);

        const row_idx = self.entities.len();
        _ = try self.entities.append(gpa, entity);
        errdefer self.entities.swapRemove(row_idx);

        _ = try self.tag_masks.append(gpa, initial_tag_mask);
        errdefer self.tag_masks.swapRemove(row_idx);

        var written_cols: usize = 0;
        errdefer {
            var rollback: usize = 0;
            while (rollback < written_cols) : (rollback += 1) {
                self.columns[rollback].swapRemove(row_idx);
            }
        }

        for (self.col_indices, 0..) |maybe_col, i| {
            if (maybe_col) |col_idx| {
                const raw_ptr = raw_values[i] orelse return error.NullComponentData;
                _ = try self.columns[col_idx].appendRaw(gpa, raw_ptr);
                written_cols += 1;
            }
        }

        return row_idx;
    }

    /// Удаляет строку за O(1) и возвращает сдвинутый ID.
    pub fn swapRemoveRow(self: *Self, row_idx: usize) ?EntityID {
        assert(row_idx < self.entities.len());

        const last_idx = self.entities.len() - 1;
        const moved: ?EntityID = if (row_idx != last_idx) self.entities.getPtr(last_idx).* else null;

        self.entities.swapRemove(row_idx);
        self.tag_masks.swapRemove(row_idx);
        for (self.columns) |*col| col.swapRemove(row_idx);

        return moved;
    }

    /// Возвращает число активных страниц в архетипе.
    pub inline fn pageCount(self: *const Self) usize {
        return self.entities.activePageCount();
    }

    /// Возвращает срез сущностей страницы `page_idx`.
    pub inline fn getPageEntities(self: *Self, page_idx: usize) []const EntityID {
        return self.entities.pageSlice(page_idx);
    }

    /// Возвращает срез масок тегов страницы `page_idx`.
    pub inline fn getPageTagMasks(self: *Self, page_idx: usize) []u64 {
        return self.tag_masks.pageSlice(page_idx);
    }

    /// Возвращает сырой срез колонки `col_idx` на странице.
    pub inline fn getPageColumn(self: *const Self, col_idx: usize, page_idx: usize) PageView {
        assert(col_idx < self.columns.len);
        return self.columns[col_idx].pageView(page_idx);
    }
};

test "Archetype: columns, ZST, tag masks, pages, and swapRemoveRow" {
    const Pos = extern struct { x: f32, y: f32 };
    const Marker = struct {};

    const gpa = std.testing.allocator;
    const ids = [_]ComponentID{ .fromU64(0), .fromU64(1) };
    const layouts = [_]Layout{ .from(Pos), .from(Marker) };

    var arch: Archetype = try .init(gpa, &ids, &layouts, 3);
    defer arch.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), arch.columns.len);
    try std.testing.expect(arch.hasComponent(.fromU64(1)));
    try std.testing.expectEqual(@as(?*DynamicArrayPages, null), arch.getColumn(.fromU64(1)));

    const e1: EntityID = .{ .index = 0, .generation = 0 };
    const e2: EntityID = .{ .index = 1, .generation = 0 };
    const p1: Pos = .{ .x = 10, .y = 20 };
    const p2: Pos = .{ .x = 30, .y = 40 };

    try std.testing.expectError(error.NullComponentData, arch.addRow(gpa, e1, 0, &.{ null, null }));

    const row0 = try arch.addRow(gpa, e1, 0b0001, &.{ @ptrCast(&p1), null });
    const row1 = try arch.addRow(gpa, e2, 0b0010, &.{ @ptrCast(&p2), null });
    try std.testing.expectEqual(@as(usize, 0), row0);
    try std.testing.expectEqual(@as(usize, 1), row1);
    try std.testing.expectEqual(@as(usize, 1), arch.pageCount());
    try std.testing.expectEqual(@as(usize, 2), arch.getPageEntities(0).len);

    arch.setTagMask(row0, 0b0100);
    try std.testing.expect(arch.hasTagMask(row0, 0b0101));

    const moved = arch.swapRemoveRow(0);
    try std.testing.expect(moved.?.eql(e2));
    try std.testing.expectEqual(@as(usize, 1), arch.rowCount());
    const moved_pos: *Pos = @ptrCast(@alignCast(arch.getRawComponent(.fromU64(0), 0).?));
    try std.testing.expectEqual(@as(f32, 30), moved_pos.x);
}

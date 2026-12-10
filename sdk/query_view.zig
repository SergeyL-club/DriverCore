const std = @import("std");
const mod = @import("root.zig");

const assert = std.debug.assert;

/// C-ABI пачка выровненных колонок одной страницы для системы.
pub const PageBatch = extern struct {
    entities: [*]const mod.EntityID,
    columns: [*]const [*]u8,
    column_count: usize,
    len: usize,
    dt: f32,
};

/// Типизированный вид страницы для `QuerySchema(term_list)`.
pub fn QueryView(comptime term_list: []const mod.QueryTerm) type {
    return extern struct {
        batch: *const PageBatch,

        /// Возвращает `dt` текущего кадра.
        pub inline fn dt(self: @This()) f32 {
            return self.batch.dt;
        }

        /// Возвращает срез `EntityID` текущей страницы.
        pub inline fn entities(self: @This()) []const mod.EntityID {
            if (self.batch.len == 0) return &.{};
            return self.batch.entities[0..self.batch.len];
        }

        /// Возвращает мутабельный срез колонки `Target`.
        pub fn write(self: @This(), comptime Target: type) []Target {
            const col_idx = comptime findTermColumn(term_list, Target, .write);
            const ptr: [*]Target = @ptrCast(@alignCast(self.batch.columns[col_idx]));
            return ptr[0..self.batch.len];
        }

        /// Возвращает константный срез колонки `Target`.
        pub fn read(self: @This(), comptime Target: type) []const Target {
            const col_idx = comptime findTermColumn(term_list, Target, .read);
            const ptr: [*]const Target = @ptrCast(@alignCast(self.batch.columns[col_idx]));
            return ptr[0..self.batch.len];
        }
    };
}

fn findTermColumn(comptime term_list: []const mod.QueryTerm, comptime Target: type, comptime want: mod.QueryTermKind) usize {
    comptime var data_col: usize = 0;
    inline for (term_list) |term| {
        const has_col = term.kind == .read or term.kind == .write;
        if (std.mem.eql(u8, term.name.atSlice(), @typeName(Target))) {
            assert(term.kind == want);
            return data_col;
        }
        if (has_col) data_col += 1;
    }
    @compileError("QueryView: missing term " ++ @typeName(Target));
}

test "QueryView: reads dt, entities, and maps write/read columns" {
    const Pos = extern struct { x: f32, y: f32 };
    const Vel = extern struct { vx: f32, vy: f32 };
    const Tag = extern struct {};

    const Q = mod.QuerySchema(&.{
        .with(Tag),
        .write(Pos),
        .read(Vel),
    });

    const ids = [_]mod.EntityID{
        .{ .index = 10, .generation = 1 },
        .{ .index = 11, .generation = 2 },
    };
    var pos = [_]Pos{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 } };
    var vel = [_]Vel{ .{ .vx = 10, .vy = 20 }, .{ .vx = 30, .vy = 40 } };
    const cols = [_][*]u8{ @ptrCast(&pos), @ptrCast(&vel) };

    const batch: PageBatch = .{
        .entities = &ids,
        .columns = &cols,
        .column_count = cols.len,
        .len = pos.len,
        .dt = 0.5,
    };
    const view: Q.View = .{ .batch = &batch };

    try std.testing.expect(view.entities()[0].eql(ids[0]));
    try std.testing.expect(view.entities()[1].eql(ids[1]));

    for (view.write(Pos), view.read(Vel)) |*p, v| {
        p.x += v.vx * view.dt();
        p.y += v.vy * view.dt();
    }

    try std.testing.expectEqual(@as(f32, 6), pos[0].x);
    try std.testing.expectEqual(@as(f32, 12), pos[0].y);
    try std.testing.expectEqual(@as(f32, 18), pos[1].x);
    try std.testing.expectEqual(@as(f32, 24), pos[1].y);
}

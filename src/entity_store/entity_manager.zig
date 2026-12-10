const std = @import("std");
const sdk = @import("sdk");
const mod = @import("root.zig");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const EntityID = sdk.EntityID;

const ArrayPages = mod.ArrayPages;

/// Метаданные размещения сущности в архетипе.
pub const EntityRecord = struct {
    pub const Self = @This();

    /// Маркер непривязанного архетипа.
    pub const INVALID_ARCHETYPE: usize = std.math.maxInt(usize);
    /// Маркер непривязанной строки.
    pub const INVALID_ROW: usize = std.math.maxInt(usize);

    /// Индекс архетипа сущности.
    archetype_idx: usize,
    /// Индекс строки внутри архетипа.
    row_idx: usize,
    /// Текущее поколение слота.
    generation: u32,

    /// Пустая неактивная запись слота.
    pub const empty: Self = .{
        .archetype_idx = INVALID_ARCHETYPE,
        .row_idx = INVALID_ROW,
        .generation = 0,
    };

    /// Создаёт активную запись размещения сущности.
    pub inline fn init(archetype_idx: usize, row_idx: usize, generation: u32) Self {
        return .{
            .archetype_idx = archetype_idx,
            .row_idx = row_idx,
            .generation = generation,
        };
    }

    /// Проверяет привязку слота к архетипу и строке.
    pub inline fn isAssigned(self: Self) bool {
        return self.archetype_idx != INVALID_ARCHETYPE and self.row_idx != INVALID_ROW;
    }

    /// Проверяет активность слота и совпадение поколения.
    pub inline fn isAlive(self: Self, expected_gen: u32) bool {
        return self.generation == expected_gen and self.isAssigned();
    }
};

/// Менеджер слотов сущностей с защитой от ABA.
pub const EntityManager = struct {
    pub const Self = @This();

    /// Ошибки выделения слота сущности.
    pub const ErrorSpawn = Allocator.Error || error{EntityLimitReached};

    /// Ошибки освобождения слота сущности.
    pub const ErrorDestroy = Allocator.Error || error{DeadEntity};

    /// Общий набор ошибок `EntityManager`.
    pub const Error = ErrorSpawn || ErrorDestroy;

    records: ArrayPages(EntityRecord),
    free_indices: std.ArrayListUnmanaged(u32),
    alive_count: usize,

    /// Пустой неинициализированный менеджер.
    pub const empty: Self = .{
        .records = .empty,
        .free_indices = .empty,
        .alive_count = 0,
    };

    /// Создаёт менеджер со страницей `2^page_shift`.
    pub fn init(page_shift: u6) Self {
        return .{
            .records = .init(page_shift),
            .free_indices = .empty,
            .alive_count = 0,
        };
    }

    /// Освобождает записи слотов и список свободных индексов.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        self.records.deinit(gpa);
        self.free_indices.deinit(gpa);
        self.* = .empty;
    }

    /// Выделяет новый или свободный слот и возвращает ID.
    pub fn spawn(self: *Self, gpa: Allocator) ErrorSpawn!EntityID {
        if (self.free_indices.pop()) |reused_idx| {
            const rec = self.records.getPtr(reused_idx);
            assert(!rec.isAssigned());
            self.alive_count += 1;
            return .{ .index = reused_idx, .generation = rec.generation };
        }

        if (self.records.len() >= EntityID.INVALID_INDEX) {
            return error.EntityLimitReached;
        }

        const new_idx: u32 = @intCast(self.records.len());
        _ = try self.records.append(gpa, .empty);
        self.alive_count += 1;
        return .{ .index = new_idx, .generation = 0 };
    }

    /// Проверяет, жива ли сущность с учётом поколения.
    pub inline fn isAlive(self: *const Self, id: EntityID) bool {
        if (!id.isValid() or id.index >= self.records.len()) return false;
        return self.records.getPtr(id.index).isAlive(id.generation);
    }

    /// Возвращает запись слота при совпадении поколения.
    pub inline fn getRecord(self: *const Self, id: EntityID) ?*EntityRecord {
        if (!id.isValid() or id.index >= self.records.len()) return null;
        const rec = self.records.getPtr(id.index);
        if (rec.generation != id.generation) return null;
        return rec;
    }

    /// Сбрасывает слот, растит поколение и возвращает в пул.
    pub fn destroy(self: *Self, gpa: Allocator, id: EntityID) ErrorDestroy!void {
        if (!id.isValid() or id.index >= self.records.len()) return error.DeadEntity;

        const rec = self.records.getPtr(id.index);
        if (!rec.isAlive(id.generation)) return error.DeadEntity;

        rec.archetype_idx = EntityRecord.INVALID_ARCHETYPE;
        rec.row_idx = EntityRecord.INVALID_ROW;
        rec.generation +%= 1;

        try self.free_indices.append(gpa, id.index);
        self.alive_count -= 1;
    }
};

test "EntityManager: spawn, generation bump on destroy, and slot reuse" {
    const gpa = std.testing.allocator;
    var em: EntityManager = .init(3);
    defer em.deinit(gpa);

    const e1 = try em.spawn(gpa);
    const e2 = try em.spawn(gpa);
    try std.testing.expectEqual(@as(u32, 0), e1.index);
    try std.testing.expectEqual(@as(u32, 0), e1.generation);
    try std.testing.expectEqual(@as(usize, 2), em.alive_count);

    em.getRecord(e1).?.* = .init(0, 0, e1.generation);
    try std.testing.expect(em.isAlive(e1));

    try em.destroy(gpa, e1);
    try std.testing.expect(!em.isAlive(e1));
    try std.testing.expectEqual(@as(usize, 1), em.alive_count);
    try std.testing.expectError(error.DeadEntity, em.destroy(gpa, e1));

    // Повторное выделение забирает индекс 0 с поколением 1
    const e3 = try em.spawn(gpa);
    try std.testing.expectEqual(@as(u32, 0), e3.index);
    try std.testing.expectEqual(@as(u32, 1), e3.generation);
    try std.testing.expect(!e1.eql(e3));
    try std.testing.expectEqual(@as(u32, 1), e2.index);
}

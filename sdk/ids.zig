const std = @import("std");

/// Идентификатор сущности с защитой от ABA через поколение.
pub const EntityID = extern struct {
    pub const Self = @This();

    /// Индекс пустого или невалидного слота сущности.
    pub const INVALID_INDEX: u32 = std.math.maxInt(u32);

    /// Индекс слота в менеджере сущностей.
    index: u32,
    /// Поколение слота на момент создания.
    generation: u32,

    /// Пустой невалидный идентификатор сущности.
    pub const empty: Self = .{
        .index = INVALID_INDEX,
        .generation = 0,
    };

    /// Проверяет, что идентификатор не равен `.empty`.
    pub inline fn isValid(self: Self) bool {
        return self.index != INVALID_INDEX;
    }

    /// Проверяет совпадение индекса и поколения.
    pub inline fn eql(self: Self, other: Self) bool {
        return self.index == other.index and self.generation == other.generation;
    }

    /// Упаковывает идентификатор в `u64` для таблиц и ключей.
    pub inline fn toU64(self: Self) u64 {
        return (@as(u64, self.generation) << 32) | @as(u64, self.index);
    }
};

/// Идентификатор зарегистрированного типа компонента.
pub const ComponentID = extern struct {
    pub const Self = @This();

    /// Значение невалидного идентификатора компонента.
    pub const INVALID_ID: u64 = std.math.maxInt(u64);

    /// Числовое значение идентификатора.
    id: u64,

    /// Пустой невалидный идентификатор компонента.
    pub const empty: Self = .{
        .id = INVALID_ID,
    };

    /// Создаёт `ComponentID` из целого числа.
    pub inline fn fromU64(raw: u64) Self {
        return .{ .id = raw };
    }

    /// Проверяет, что идентификатор валиден.
    pub inline fn isValid(self: Self) bool {
        return self.id != INVALID_ID;
    }

    /// Проверяет равенство двух идентификаторов.
    pub inline fn eql(self: Self, other: Self) bool {
        return self.id == other.id;
    }
};

/// Нетипизированный идентификатор глобального ресурса мира.
pub const ResourceID = extern struct {
    pub const Self = @This();

    /// Значение невалидного идентификатора ресурса.
    pub const INVALID_ID: u64 = std.math.maxInt(u64);

    /// Числовое значение идентификатора в реестре мира.
    id: u64,

    /// Пустой невалидный идентификатор ресурса.
    pub const empty: Self = .{
        .id = INVALID_ID,
    };

    /// Создаёт `ResourceID` из целого числа.
    pub inline fn fromU64(raw: u64) Self {
        return .{ .id = raw };
    }

    /// Преобразует `ComponentID` в `ResourceID`.
    pub inline fn fromComponent(comp_id: ComponentID) Self {
        return .{ .id = comp_id.id };
    }

    /// Преобразует `ResourceID` в `ComponentID`.
    pub inline fn toComponent(self: Self) ComponentID {
        return .{ .id = self.id };
    }

    /// Проверяет, что идентификатор валиден.
    pub inline fn isValid(self: Self) bool {
        return self.id != INVALID_ID;
    }

    /// Проверяет равенство двух идентификаторов.
    pub inline fn eql(self: Self, other: Self) bool {
        return self.id == other.id;
    }
};

/// Типизированный C-ABI хэндл глобального ресурса типа `Target`.
pub fn ResourceHandle(comptime Target: type) type {
    _ = Target;
    return extern struct {
        pub const Self = @This();

        /// Базовый нетипизированный идентификатор ресурса.
        raw: ResourceID,

        /// Пустой невалидный хэндл ресурса.
        pub const empty: Self = .{
            .raw = .empty,
        };

        /// Создаёт типизированный хэндл из `ResourceID`.
        pub inline fn fromRaw(raw: ResourceID) Self {
            return .{ .raw = raw };
        }

        /// Проверяет, что хэндл привязан к зарегистрированному ресурсу.
        pub inline fn isValid(self: Self) bool {
            return self.raw.isValid();
        }

        /// Проверяет совпадение двух хэндлов одного типа.
        pub inline fn eql(self: Self, other: Self) bool {
            return self.raw.eql(other.raw);
        }
    };
}

test "EntityID: validity, equality, and u64 packing" {
    const empty: EntityID = .empty;
    try std.testing.expect(!empty.isValid());

    const e1: EntityID = .{ .index = 42, .generation = 3 };
    const e2: EntityID = .{ .index = 42, .generation = 3 };
    const e3: EntityID = .{ .index = 42, .generation = 4 };

    try std.testing.expect(e1.isValid());
    try std.testing.expect(e1.eql(e2));
    try std.testing.expect(!e1.eql(e3));
    try std.testing.expectEqual((@as(u64, 3) << 32) | 42, e1.toU64());
}

test "ComponentID: validity, conversion, and equality" {
    const empty: ComponentID = .empty;
    try std.testing.expect(!empty.isValid());

    const c1: ComponentID = .fromU64(7);
    const c2: ComponentID = .fromU64(7);
    const c3: ComponentID = .fromU64(8);

    try std.testing.expect(c1.isValid());
    try std.testing.expectEqual(@as(u64, 7), c1.id);
    try std.testing.expect(c1.eql(c2));
    try std.testing.expect(!c1.eql(c3));
}

test "ResourceID and ResourceHandle: validity, conversion, and equality" {
    const CameraState = extern struct { fov: f32 };

    const empty_id: ResourceID = .empty;
    try std.testing.expect(!empty_id.isValid());

    const r1: ResourceID = .fromComponent(.fromU64(12));
    try std.testing.expect(r1.isValid());
    try std.testing.expectEqual(@as(u64, 12), r1.toComponent().id);

    const h_empty: ResourceHandle(CameraState) = .empty;
    try std.testing.expect(!h_empty.isValid());

    const h1: ResourceHandle(CameraState) = .fromRaw(r1);
    const h2: ResourceHandle(CameraState) = .fromRaw(.fromU64(12));
    try std.testing.expect(h1.isValid());
    try std.testing.expect(h1.eql(h2));
}

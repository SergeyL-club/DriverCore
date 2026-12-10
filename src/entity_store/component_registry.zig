const std = @import("std");
const sdk = @import("sdk");
const mod = @import("root.zig");

const Allocator = std.mem.Allocator;

const ComponentID = sdk.ComponentID;
const Layout = sdk.Layout;

const ArrayPages = mod.ArrayPages;

/// Реестр типов компонентов и ресурсов.
pub const ComponentRegistry = struct {
    pub const Self = @This();

    /// Ошибки регистрации типа по имени и `Layout`.
    pub const ErrorRegister = Allocator.Error || error{
        EmptyComponentName,
        ComponentLayoutMismatch,
    };

    /// Общий набор ошибок `ComponentRegistry`.
    pub const Error = ErrorRegister;

    /// Метаданные зарегистрированного типа.
    pub const ComponentInfo = struct {
        /// Уникальный идентификатор типа.
        id: ComponentID,
        /// Владеющая копия имени типа.
        name: []const u8,
        /// Раскладка типа в памяти.
        layout: Layout,
    };

    entries: ArrayPages(ComponentInfo),
    name_to_id: std.StringHashMapUnmanaged(ComponentID),

    /// Пустой неинициализированный реестр.
    pub const empty: Self = .{
        .entries = .empty,
        .name_to_id = .empty,
    };

    /// Создаёт реестр со страницей `2^page_shift`.
    pub fn init(page_shift: u6) Self {
        return .{
            .entries = .init(page_shift),
            .name_to_id = .empty,
        };
    }

    /// Освобождает имена, записи и индекс.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        var i: usize = 0;
        while (i < self.entries.len()) : (i += 1) {
            gpa.free(self.entries.getPtr(i).name);
        }
        self.entries.deinit(gpa);
        self.name_to_id.deinit(gpa);
        self.* = .empty;
    }

    /// Регистрирует тип или возвращает прежний ID.
    pub fn registerByName(self: *Self, gpa: Allocator, name: []const u8, layout: Layout) ErrorRegister!ComponentID {
        if (name.len == 0) return error.EmptyComponentName;

        if (self.name_to_id.get(name)) |existing_id| {
            const info = self.getInfo(existing_id).?;
            if (!info.layout.eql(layout)) {
                return error.ComponentLayoutMismatch;
            }
            return existing_id;
        }

        const owned_name = try gpa.dupe(u8, name);
        errdefer gpa.free(owned_name);

        const new_id: ComponentID = .fromU64(self.entries.len());
        _ = try self.entries.append(gpa, .{
            .id = new_id,
            .name = owned_name,
            .layout = layout,
        });
        errdefer self.entries.swapRemove(self.entries.len() - 1);

        try self.name_to_id.put(gpa, owned_name, new_id);
        return new_id;
    }

    /// Регистрирует Zig-тип `Target` по `@typeName(Target)`.
    pub fn register(self: *Self, gpa: Allocator, comptime Target: type) ErrorRegister!ComponentID {
        return self.registerByName(gpa, @typeName(Target), .from(Target));
    }

    /// Ищет `ComponentID` по имени типа.
    pub inline fn getIdByName(self: *const Self, name: []const u8) ?ComponentID {
        return self.name_to_id.get(name);
    }

    /// Возвращает запись типа по `id` или `null`.
    pub inline fn getInfo(self: *const Self, id: ComponentID) ?*const ComponentInfo {
        if (!id.isValid() or id.id >= self.entries.len()) return null;
        return self.entries.getPtr(id.id);
    }

    /// Возвращает `Layout` по `id` или `null`.
    pub inline fn getLayout(self: *const Self, id: ComponentID) ?Layout {
        const info = self.getInfo(id) orelse return null;
        return info.layout;
    }

    /// Возвращает число зарегистрированных типов.
    pub inline fn count(self: *const Self) usize {
        return self.entries.len();
    }
};

test "ComponentRegistry: registration, reload lookup, and mismatch error" {
    const Position = extern struct { x: f32, y: f32 };
    const Velocity = extern struct { vx: f32, vy: f32 };
    const PositionV2 = extern struct { x: f64, y: f64 };

    const gpa = std.testing.allocator;
    var registry: ComponentRegistry = .init(4);
    defer registry.deinit(gpa);

    const pos_id = try registry.register(gpa, Position);
    const vel_id = try registry.register(gpa, Velocity);
    try std.testing.expectEqual(@as(u64, 0), pos_id.id);
    try std.testing.expectEqual(@as(u64, 1), vel_id.id);
    try std.testing.expectEqual(@as(usize, 2), registry.count());

    // Повторная регистрация с тем же Layout возвращает прежний ID
    const pos_again = try registry.registerByName(gpa, @typeName(Position), .from(Position));
    try std.testing.expect(pos_id.eql(pos_again));
    try std.testing.expectEqual(@as(usize, 2), registry.count());

    // Смена раскладки под тем же именем возвращает ошибку
    try std.testing.expectError(
        error.ComponentLayoutMismatch,
        registry.registerByName(gpa, @typeName(Position), .from(PositionV2)),
    );
    try std.testing.expectError(
        error.EmptyComponentName,
        registry.registerByName(gpa, "", .from(Position)),
    );
}

const std = @import("std");
const sdk = @import("sdk");
const mod = @import("root.zig");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const EntityID = sdk.EntityID;
const ComponentID = sdk.ComponentID;
const Layout = sdk.Layout;

const EntityManager = mod.EntityManager;
const ComponentRegistry = mod.ComponentRegistry;
const ArchetypeStore = mod.ArchetypeStore;
const ResourceStore = mod.ResourceStore;

/// Автономное хранилище сущностей, компонентов, тегов и ресурсов.
pub const World = struct {
    pub const Self = @This();

    /// Ошибки инициализации мира.
    pub const ErrorInit = ArchetypeStore.ErrorInit;

    /// Ошибки регистрации типа.
    pub const ErrorRegister = ComponentRegistry.ErrorRegister;

    /// Ошибки создания сущности.
    pub const ErrorSpawn = EntityManager.ErrorSpawn || ArchetypeStore.ErrorMigrate;

    /// Ошибки уничтожения сущности.
    pub const ErrorDestroy = EntityManager.ErrorDestroy;

    /// Ошибки операций с компонентами и тегами.
    pub const ErrorComponent = ArchetypeStore.ErrorMigrate;

    /// Ошибки операций с ресурсами.
    pub const ErrorResource = ResourceStore.Error;

    /// Общий набор ошибок `World`.
    pub const Error = ErrorInit ||
        ErrorRegister ||
        ErrorSpawn ||
        ErrorDestroy ||
        ErrorComponent ||
        ErrorResource;

    /// Степень двойки размера страницы по умолчанию (`64`).
    pub const DEFAULT_PAGE_SHIFT: u6 = 6;

    entities: EntityManager,
    registry: ComponentRegistry,
    archetypes: ArchetypeStore,
    resources: ResourceStore,

    /// Пустой неинициализированный мир.
    pub const empty: Self = .{
        .entities = .empty,
        .registry = .empty,
        .archetypes = .empty,
        .resources = .empty,
    };

    /// Создаёт мир со страницей `2^page_shift`.
    pub fn init(gpa: Allocator, page_shift: u6) ErrorInit!Self {
        return .{
            .entities = .init(page_shift),
            .registry = .init(page_shift),
            .archetypes = try .init(gpa, page_shift),
            .resources = .empty,
        };
    }

    /// Освобождает все хранилища мира.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        self.resources.deinit(gpa);
        self.archetypes.deinit(gpa);
        self.registry.deinit(gpa);
        self.entities.deinit(gpa);
        self.* = .empty;
    }

    /// Регистрирует тип по имени и `Layout`.
    pub fn registerRaw(self: *Self, gpa: Allocator, name: []const u8, layout: Layout) ErrorRegister!ComponentID {
        return self.registry.registerByName(gpa, name, layout);
    }

    /// Регистрирует Zig-тип `Target` и возвращает ID.
    pub fn register(self: *Self, gpa: Allocator, comptime Target: type) ErrorRegister!ComponentID {
        return self.registry.register(gpa, Target);
    }

    /// Создаёт живую сущность в пустом архетипе `0`.
    pub fn spawn(self: *Self, gpa: Allocator) ErrorSpawn!EntityID {
        const entity = try self.entities.spawn(gpa);
        errdefer self.entities.destroy(gpa, entity) catch {};

        try self.archetypes.attachEmptyEntity(gpa, &self.entities, entity);
        return entity;
    }

    /// Проверяет, жива ли сущность `entity`.
    pub inline fn isAlive(self: *const Self, entity: EntityID) bool {
        return self.entities.isAlive(entity);
    }

    /// Удаляет сущность и все её компоненты.
    pub fn destroy(self: *Self, gpa: Allocator, entity: EntityID) ErrorDestroy!void {
        if (!self.entities.isAlive(entity)) return error.DeadEntity;
        self.archetypes.detachEntity(&self.entities, entity);
        try self.entities.destroy(gpa, entity);
    }

    /// Устанавливает биты `mask` в маске тегов сущности.
    pub fn setTagMask(self: *Self, entity: EntityID, mask: u64) ErrorComponent!void {
        const rec = self.entities.getRecord(entity) orelse return error.DeadEntity;
        if (!rec.isAssigned()) return error.DeadEntity;
        self.archetypes.get(rec.archetype_idx).setTagMask(rec.row_idx, mask);
    }

    /// Сбрасывает биты `mask` в маске тегов сущности.
    pub fn clearTagMask(self: *Self, entity: EntityID, mask: u64) ErrorComponent!void {
        const rec = self.entities.getRecord(entity) orelse return error.DeadEntity;
        if (!rec.isAssigned()) return error.DeadEntity;
        self.archetypes.get(rec.archetype_idx).clearTagMask(rec.row_idx, mask);
    }

    /// Проверяет наличие всех битов `mask` у сущности.
    pub fn hasTagMask(self: *const Self, entity: EntityID, mask: u64) bool {
        const rec = self.entities.getRecord(entity) orelse return false;
        if (!rec.isAssigned()) return false;
        return self.archetypes.getConst(rec.archetype_idx).hasTagMask(rec.row_idx, mask);
    }

    /// Добавляет компонент `comp_id` из байтов `raw_value`.
    pub fn addComponentRaw(self: *Self, gpa: Allocator, entity: EntityID, comp_id: ComponentID, raw_value: ?[*]const u8) ErrorComponent!void {
        try self.archetypes.migrateAddComponent(gpa, &self.registry, &self.entities, entity, comp_id, raw_value);
    }

    /// Типизированно добавляет компонент `value` к сущности.
    pub fn addComponent(self: *Self, gpa: Allocator, entity: EntityID, comp_id: ComponentID, value: anytype) ErrorComponent!void {
        const Value = @TypeOf(value);
        assert(Layout.from(Value).eql(self.registry.getLayout(comp_id).?));
        const raw: ?[*]const u8 = if (@sizeOf(Value) == 0) null else @ptrCast(&value);
        try self.addComponentRaw(gpa, entity, comp_id, raw);
    }

    /// Удаляет компонент `comp_id` у сущности `entity`.
    pub fn removeComponent(self: *Self, gpa: Allocator, entity: EntityID, comp_id: ComponentID) ErrorComponent!void {
        try self.archetypes.migrateRemoveComponent(gpa, &self.registry, &self.entities, entity, comp_id);
    }

    /// Проверяет наличие компонента `comp_id` у сущности.
    pub fn hasComponent(self: *const Self, entity: EntityID, comp_id: ComponentID) bool {
        const rec = self.entities.getRecord(entity) orelse return false;
        if (!rec.isAssigned()) return false;
        return self.archetypes.getConst(rec.archetype_idx).hasComponent(comp_id);
    }

    /// Возвращает сырой указатель на компонент или `null`.
    pub fn getComponentRaw(self: *Self, entity: EntityID, comp_id: ComponentID) ?[*]u8 {
        const rec = self.entities.getRecord(entity) orelse return null;
        if (!rec.isAssigned()) return null;
        return self.archetypes.get(rec.archetype_idx).getRawComponent(comp_id, rec.row_idx);
    }

    /// Возвращает типизированный указатель `*Target` или `null`.
    pub fn getComponent(self: *Self, comptime Target: type, entity: EntityID, comp_id: ComponentID) ?*Target {
        const raw = self.getComponentRaw(entity, comp_id) orelse return null;
        assert(Layout.from(Target).eql(self.registry.getLayout(comp_id).?));
        return @ptrCast(@alignCast(raw));
    }

    /// Устанавливает или обновляет ресурс из байтов.
    pub fn insertResourceRaw(self: *Self, gpa: Allocator, comp_id: ComponentID, raw_data: ?[*]const u8) ErrorResource!void {
        try self.resources.insertRaw(gpa, &self.registry, comp_id, raw_data);
    }

    /// Типизированно устанавливает или обновляет ресурс.
    pub fn insertResource(self: *Self, gpa: Allocator, comp_id: ComponentID, value: anytype) ErrorResource!void {
        try self.resources.insert(gpa, &self.registry, comp_id, value);
    }

    /// Возвращает сырой указатель на ресурс или `null`.
    pub inline fn getResourceRaw(self: *const Self, comp_id: ComponentID) ?[*]u8 {
        return self.resources.getRaw(comp_id);
    }

    /// Возвращает типизированный указатель `*Target` на ресурс.
    pub inline fn getResource(self: *const Self, comptime Target: type, comp_id: ComponentID) ?*Target {
        return self.resources.getPtr(Target, comp_id);
    }

    /// Удаляет ресурс `comp_id` из мира.
    pub fn removeResource(self: *Self, gpa: Allocator, comp_id: ComponentID) ErrorResource!void {
        try self.resources.remove(gpa, comp_id);
    }
};

test "World: entities, components, tag masks, and resources" {
    const Pos = extern struct { x: f32, y: f32 };
    const Marker = struct {};
    const WorldTime = extern struct { dt: f32 };

    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer world.deinit(gpa);

    const pos_id = try world.register(gpa, Pos);
    const marker_id = try world.register(gpa, Marker);
    const time_id = try world.register(gpa, WorldTime);

    try world.insertResource(gpa, time_id, WorldTime{ .dt = 0.016 });
    try std.testing.expectEqual(@as(f32, 0.016), world.getResource(WorldTime, time_id).?.dt);

    const hero = try world.spawn(gpa);
    try world.addComponent(gpa, hero, pos_id, Pos{ .x = 100, .y = 200 });
    try world.addComponent(gpa, hero, marker_id, Marker{});
    try world.setTagMask(hero, 0b0011);

    try std.testing.expect(world.hasTagMask(hero, 0b0011));
    try std.testing.expectEqual(@as(f32, 100), world.getComponent(Pos, hero, pos_id).?.x);

    try world.clearTagMask(hero, 0b0001);
    try std.testing.expect(!world.hasTagMask(hero, 0b0001));
    try std.testing.expect(world.hasTagMask(hero, 0b0010));

    try world.removeComponent(gpa, hero, marker_id);
    try std.testing.expect(!world.hasComponent(hero, marker_id));

    try world.destroy(gpa, hero);
    try std.testing.expect(!world.isAlive(hero));
}

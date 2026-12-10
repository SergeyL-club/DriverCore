const std = @import("std");
const sdk = @import("sdk");
const entity_store = @import("entity_store");

const Allocator = std.mem.Allocator;

const EntityID = sdk.EntityID;
const ComponentID = sdk.ComponentID;

const World = entity_store.World;

/// Поведение связи при уничтожении целевой сущности.
pub const LinkPolicy = enum(u8) {
    /// Сбросить `target` в `.empty`, оставив источник живым.
    clear_link = 0,
    /// Уничтожить сущность-источник на барьере очистки.
    destroy_source = 1,
};

/// Направленная связь от сущности-источника к `target`.
pub const EntityLink = extern struct {
    pub const Self = @This();

    target: EntityID,

    /// Пустая неактивная связь.
    pub const empty: Self = .{
        .target = .empty,
    };

    /// Создаёт связь, указывающую на `target`.
    pub inline fn to(target: EntityID) Self {
        return .{ .target = target };
    }

    /// Проверяет, задана ли валидная цель.
    pub inline fn isValid(self: Self) bool {
        return self.target.isValid();
    }
};

/// Факт доступа к компоненту цели через связь `link_id`.
pub const LinkAccess = extern struct {
    link_id: ComponentID,
    target_component: ComponentID,
    writable: bool,
};

/// Описание зарегистрированного типа связи (ресурс `1` на мир).
pub const LinkRule = struct {
    link_id: ComponentID,
    policy: LinkPolicy,
};

/// Реестр правил связей, хранимый ресурсом в `World`.
pub const LinkRules = struct {
    pub const Self = @This();

    /// Ошибки добавления правила связи.
    pub const ErrorRegister = Allocator.Error;

    /// Общий набор ошибок `LinkRules`.
    pub const Error = ErrorRegister;

    items: std.ArrayListUnmanaged(LinkRule),

    /// Пустой список правил связей.
    pub const empty: Self = .{
        .items = .empty,
    };

    /// Освобождает список правил связей.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        self.items.deinit(gpa);
        self.* = .empty;
    }

    /// Сохраняет или обновляет политику для `link_id`.
    pub fn put(self: *Self, gpa: Allocator, link_id: ComponentID, policy: LinkPolicy) ErrorRegister!void {
        for (self.items.items) |*rule| {
            if (rule.link_id.eql(link_id)) {
                rule.policy = policy;
                return;
            }
        }
        try self.items.append(gpa, .{ .link_id = link_id, .policy = policy });
    }

    /// Возвращает политику для `link_id` или `null`.
    pub fn getPolicy(self: *const Self, link_id: ComponentID) ?LinkPolicy {
        for (self.items.items) |rule| {
            if (rule.link_id.eql(link_id)) return rule.policy;
        }
        return null;
    }
};

/// Регистрирует тип связи и сохраняет его политику.
pub fn registerLink(world: *World, gpa: Allocator, name: []const u8, policy: LinkPolicy) !ComponentID {
    const rules_id = try world.register(gpa, LinkRules);
    if (world.getResource(LinkRules, rules_id) == null) {
        try world.insertResource(gpa, rules_id, LinkRules.empty);
    }

    const link_id = try world.registerRaw(gpa, name, .from(EntityLink));
    const rules = world.getResource(LinkRules, rules_id).?;
    try rules.put(gpa, link_id, policy);
    return link_id;
}

/// Освобождает память ресурса `LinkRules` в `world`.
pub fn deinitRules(world: *World, gpa: Allocator) void {
    const rules_id = world.registry.getIdByName(@typeName(LinkRules)) orelse return;
    if (world.getResource(LinkRules, rules_id)) |rules| {
        rules.deinit(gpa);
    }
}

/// Ставит или обновляет связь `link_id` на `source`.
pub fn setLink(world: *World, gpa: Allocator, source: EntityID, link_id: ComponentID, target: EntityID) !void {
    const value: EntityLink = .to(target);
    if (world.getComponent(EntityLink, source, link_id)) |existing| {
        existing.* = value;
        return;
    }
    try world.addComponent(gpa, source, link_id, value);
}

/// Возвращает живую цель связи `link_id` или `null`.
pub fn getLiveTarget(world: *World, source: EntityID, link_id: ComponentID) ?EntityID {
    const lnk = world.getComponent(EntityLink, source, link_id) orelse return null;
    if (!lnk.isValid() or !world.isAlive(lnk.target)) return null;
    return lnk.target;
}

/// Снимает компонент связи `link_id` с `source`.
pub fn clearLink(world: *World, gpa: Allocator, source: EntityID, link_id: ComponentID) !void {
    try world.removeComponent(gpa, source, link_id);
}

/// Чистит мёртвые цели по `LinkRules` (с каскадом).
pub fn cleanupDeadTargets(world: *World, gpa: Allocator) !void {
    const rules_id = world.registry.getIdByName(@typeName(LinkRules)) orelse return;
    const rules = world.getResource(LinkRules, rules_id) orelse return;

    var to_destroy: std.ArrayListUnmanaged(EntityID) = .empty;
    defer to_destroy.deinit(gpa);

    while (true) {
        to_destroy.clearRetainingCapacity();

        for (rules.items.items) |rule| {
            const arch_indices = world.archetypes.getArchetypesWith(rule.link_id);
            for (arch_indices) |arch_idx| {
                const arch = world.archetypes.get(arch_idx);
                const col = arch.getColumn(rule.link_id) orelse continue;

                var row: usize = 0;
                while (row != arch.rowCount()) : (row += 1) {
                    const lnk: *EntityLink = @ptrCast(@alignCast(col.getRawPtr(row)));
                    if (!lnk.isValid() or world.isAlive(lnk.target)) continue;

                    switch (rule.policy) {
                        .clear_link => lnk.target = .empty,
                        .destroy_source => {
                            const src = arch.entities.getPtr(row).*;
                            try appendUnique(gpa, &to_destroy, src);
                        },
                    }
                }
            }
        }

        if (to_destroy.items.len == 0) break;
        for (to_destroy.items) |src| {
            if (world.isAlive(src)) {
                try world.destroy(gpa, src);
            }
        }
    }
}

fn appendUnique(gpa: Allocator, list: *std.ArrayListUnmanaged(EntityID), entity: EntityID) Allocator.Error!void {
    for (list.items) |existing| {
        if (existing.eql(entity)) return;
    }
    try list.append(gpa, entity);
}

test "entity_link: clear_link, destroy_source cascade, and live target" {
    const gpa = std.testing.allocator;
    var world: World = try .init(gpa, World.DEFAULT_PAGE_SHIFT);
    defer {
        deinitRules(&world, gpa);
        world.deinit(gpa);
    }

    const target_link = try registerLink(&world, gpa, "link.target", .clear_link);
    const child_of = try registerLink(&world, gpa, "link.child_of", .destroy_source);

    const boss = try world.spawn(gpa);
    const turret = try world.spawn(gpa);
    const barrel = try world.spawn(gpa);
    const watcher = try world.spawn(gpa);

    try setLink(&world, gpa, turret, child_of, boss);
    try setLink(&world, gpa, barrel, child_of, turret);
    try setLink(&world, gpa, watcher, target_link, boss);

    try std.testing.expect(getLiveTarget(&world, watcher, target_link).?.eql(boss));

    try world.destroy(gpa, boss);
    try cleanupDeadTargets(&world, gpa);

    // clear_link сбросил цель, но оставил watcher живым
    try std.testing.expect(world.isAlive(watcher));
    try std.testing.expectEqual(@as(?EntityID, null), getLiveTarget(&world, watcher, target_link));
    try std.testing.expect(!world.getComponent(EntityLink, watcher, target_link).?.isValid());

    // destroy_source каскадом удалил turret и barrel
    try std.testing.expect(!world.isAlive(turret));
    try std.testing.expect(!world.isAlive(barrel));
}

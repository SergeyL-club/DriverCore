const std = @import("std");
const sdk = @import("sdk");
const mod = @import("root.zig");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const EntityID = sdk.EntityID;
const ComponentID = sdk.ComponentID;
const Layout = sdk.Layout;

const Archetype = mod.Archetype;
const ArrayPages = mod.ArrayPages;
const ComponentRegistry = mod.ComponentRegistry;
const EntityManager = mod.EntityManager;

/// Хранилище архетипов и кэш переходов между ними.
pub const ArchetypeStore = struct {
    pub const Self = @This();

    /// Ошибки инициализации хранилища архетипов.
    pub const ErrorInit = Allocator.Error;

    /// Ошибки создания архетипа и миграции сущности.
    pub const ErrorMigrate = Allocator.Error || Archetype.ErrorAddRow || error{
        UnknownComponent,
        DeadEntity,
        ComponentAlreadyExists,
        ComponentNotFound,
    };

    /// Общий набор ошибок `ArchetypeStore`.
    pub const Error = ErrorInit || ErrorMigrate;

    /// Контекст хеширования отсортированной сигнатуры.
    pub const SignatureContext = struct {
        pub fn hash(_: SignatureContext, key: []const ComponentID) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            hasher.update(std.mem.sliceAsBytes(key));
            return hasher.final();
        }

        pub fn eql(_: SignatureContext, a: []const ComponentID, b: []const ComponentID) bool {
            if (a.len != b.len) return false;
            for (a, b) |id_a, id_b| {
                if (id_a.id != id_b.id) return false;
            }
            return true;
        }
    };

    /// Список индексов архетипов с заданным компонентом.
    pub const ArchetypeList = std.ArrayListUnmanaged(usize);

    archetypes: ArrayPages(Archetype),
    signature_map: std.HashMapUnmanaged([]const ComponentID, usize, SignatureContext, 80),
    component_archetypes: std.AutoHashMapUnmanaged(u64, ArchetypeList),
    page_shift: u6,

    /// Пустое неинициализированное хранилище архетипов.
    pub const empty: Self = .{
        .archetypes = .empty,
        .signature_map = .empty,
        .component_archetypes = .empty,
        .page_shift = 0,
    };

    /// Создаёт хранилище с базовым пустым архетипом `0`.
    pub fn init(gpa: Allocator, page_shift: u6) ErrorInit!Self {
        var store: Self = .{
            .archetypes = .init(page_shift),
            .signature_map = .empty,
            .component_archetypes = .empty,
            .page_shift = page_shift,
        };
        errdefer store.deinit(gpa);

        const empty_arch: Archetype = try .init(gpa, &.{}, &.{}, page_shift);
        const ptr = try store.archetypes.append(gpa, empty_arch);
        try store.signature_map.put(gpa, ptr.component_ids, 0);
        return store;
    }

    /// Освобождает все архетипы и поисковые индексы.
    pub fn deinit(self: *Self, gpa: Allocator) void {
        var i: usize = 0;
        while (i < self.archetypes.len()) : (i += 1) {
            self.archetypes.getPtr(i).deinit(gpa);
        }
        self.archetypes.deinit(gpa);
        self.signature_map.deinit(gpa);

        var it = self.component_archetypes.valueIterator();
        while (it.next()) |list| list.deinit(gpa);
        self.component_archetypes.deinit(gpa);
        self.* = .empty;
    }

    /// Возвращает индекс архетипа для `sorted_ids` или создаёт новый.
    pub fn getOrCreate(self: *Self, gpa: Allocator, registry: *const ComponentRegistry, sorted_ids: []const ComponentID) ErrorMigrate!usize {
        if (self.signature_map.get(sorted_ids)) |existing_idx| return existing_idx;

        const layouts = try gpa.alloc(Layout, sorted_ids.len);
        defer gpa.free(layouts);

        for (sorted_ids, 0..) |comp_id, i| {
            layouts[i] = registry.getLayout(comp_id) orelse return error.UnknownComponent;
        }

        var new_arch: Archetype = try .init(gpa, sorted_ids, layouts, self.page_shift);
        errdefer new_arch.deinit(gpa);

        const new_idx = self.archetypes.len();
        const stored_ptr = try self.archetypes.append(gpa, new_arch);
        try self.signature_map.put(gpa, stored_ptr.component_ids, new_idx);

        for (sorted_ids) |comp_id| {
            const gop = try self.component_archetypes.getOrPut(gpa, comp_id.id);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(gpa, new_idx);
        }

        return new_idx;
    }

    /// Возвращает индексы архетипов с компонентом `comp_id`.
    pub inline fn getArchetypesWith(self: *const Self, comp_id: ComponentID) []const usize {
        const list = self.component_archetypes.getPtr(comp_id.id) orelse return &.{};
        return list.items;
    }

    /// Возвращает общее число архетипов.
    pub inline fn count(self: *const Self) usize {
        return self.archetypes.len();
    }

    /// Возвращает мутабельный указатель на архетип `arch_idx`.
    pub inline fn get(self: *Self, arch_idx: usize) *Archetype {
        const total = self.archetypes.len();
        assert(total > arch_idx);
        return self.archetypes.getPtr(arch_idx);
    }

    /// Возвращает константный указатель на архетип `arch_idx`.
    pub inline fn getConst(self: *const Self, arch_idx: usize) *const Archetype {
        const total = self.archetypes.len();
        assert(total > arch_idx);
        return self.archetypes.getPtr(arch_idx);
    }

    /// Помещает сущность в пустой архетип `0`.
    pub fn attachEmptyEntity(self: *Self, gpa: Allocator, em: *EntityManager, entity: EntityID) ErrorMigrate!void {
        const rec = em.getRecord(entity) orelse return error.DeadEntity;
        assert(!rec.isAssigned());

        const row_idx = try self.get(0).addRow(gpa, entity, 0, &.{});
        rec.* = .init(0, row_idx, entity.generation);
    }

    /// Переносит сущность в архетип с добавлением `comp_id`.
    pub fn migrateAddComponent(self: *Self, gpa: Allocator, registry: *const ComponentRegistry, em: *EntityManager, entity: EntityID, comp_id: ComponentID, raw_value: ?[*]const u8) ErrorMigrate!void {
        const rec = em.getRecord(entity) orelse return error.DeadEntity;
        if (!rec.isAssigned()) return error.DeadEntity;

        const src_idx = rec.archetype_idx;
        const src_row = rec.row_idx;
        const src_arch = self.get(src_idx);

        if (src_arch.hasComponent(comp_id)) return error.ComponentAlreadyExists;
        const comp_layout = registry.getLayout(comp_id) orelse return error.UnknownComponent;
        if (comp_layout.size != 0 and raw_value == null) return error.NullComponentData;

        const dst_idx = src_arch.add_edges.get(comp_id.id) orelse blk: {
            const next_ids = try gpa.alloc(ComponentID, src_arch.component_ids.len + 1);
            defer gpa.free(next_ids);

            var pos: usize = 0;
            while (pos != src_arch.component_ids.len and src_arch.component_ids[pos].id != comp_id.id) : (pos += 1) {
                if (src_arch.component_ids[pos].id >= comp_id.id) break;
                next_ids[pos] = src_arch.component_ids[pos];
            }
            next_ids[pos] = comp_id;
            @memcpy(next_ids[pos + 1 ..], src_arch.component_ids[pos..]);

            const created_idx = try self.getOrCreate(gpa, registry, next_ids);
            try self.get(src_idx).add_edges.put(gpa, comp_id.id, created_idx);
            try self.get(created_idx).remove_edges.put(gpa, comp_id.id, src_idx);
            break :blk created_idx;
        };

        const src_mut = self.get(src_idx);
        const dst_mut = self.get(dst_idx);
        const new_len = dst_mut.component_ids.len;

        var stack_ptrs: [32]?[*]const u8 = undefined;
        const heap_ptrs = if (new_len >= stack_ptrs.len + 1) try gpa.alloc(?[*]const u8, new_len) else null;
        defer if (heap_ptrs) |buf| gpa.free(buf);
        const raw_ptrs = heap_ptrs orelse stack_ptrs[0..new_len];

        var s_i: usize = 0;
        for (dst_mut.component_ids, 0..) |id, d_i| {
            if (id.id == comp_id.id) {
                raw_ptrs[d_i] = raw_value;
            } else {
                raw_ptrs[d_i] = src_mut.getRawComponent(src_mut.component_ids[s_i], src_row);
                s_i += 1;
            }
        }

        const dst_row = try dst_mut.addRow(gpa, entity, src_mut.getTagMask(src_row), raw_ptrs);
        if (src_mut.swapRemoveRow(src_row)) |moved| {
            em.getRecord(moved).?.row_idx = src_row;
        }
        rec.* = .init(dst_idx, dst_row, entity.generation);
    }

    /// Переносит сущность в архетип без `comp_id`.
    pub fn migrateRemoveComponent(self: *Self, gpa: Allocator, registry: *const ComponentRegistry, em: *EntityManager, entity: EntityID, comp_id: ComponentID) ErrorMigrate!void {
        const rec = em.getRecord(entity) orelse return error.DeadEntity;
        if (!rec.isAssigned()) return error.DeadEntity;

        const src_idx = rec.archetype_idx;
        const src_row = rec.row_idx;
        const src_arch = self.get(src_idx);

        const rem_pos = src_arch.findComponentIndex(comp_id) orelse return error.ComponentNotFound;
        const new_len = src_arch.component_ids.len - 1;

        const dst_idx = src_arch.remove_edges.get(comp_id.id) orelse blk: {
            const next_ids = try gpa.alloc(ComponentID, new_len);
            defer gpa.free(next_ids);
            @memcpy(next_ids[0..rem_pos], src_arch.component_ids[0..rem_pos]);
            @memcpy(next_ids[rem_pos..], src_arch.component_ids[rem_pos + 1 ..]);

            const created_idx = try self.getOrCreate(gpa, registry, next_ids);
            try self.get(src_idx).remove_edges.put(gpa, comp_id.id, created_idx);
            try self.get(created_idx).add_edges.put(gpa, comp_id.id, src_idx);
            break :blk created_idx;
        };

        const src_mut = self.get(src_idx);
        const dst_mut = self.get(dst_idx);

        var stack_ptrs: [32]?[*]const u8 = undefined;
        const heap_ptrs = if (new_len > stack_ptrs.len) try gpa.alloc(?[*]const u8, new_len) else null;
        defer if (heap_ptrs) |buf| gpa.free(buf);
        const raw_ptrs = heap_ptrs orelse stack_ptrs[0..new_len];

        for (dst_mut.component_ids, 0..) |id, i| {
            raw_ptrs[i] = src_mut.getRawComponent(id, src_row);
        }

        const dst_row = try dst_mut.addRow(gpa, entity, src_mut.getTagMask(src_row), raw_ptrs);
        if (src_mut.swapRemoveRow(src_row)) |moved| {
            em.getRecord(moved).?.row_idx = src_row;
        }
        rec.* = .init(dst_idx, dst_row, entity.generation);
    }

    /// Удаляет сущность из архетипа и правит сдвинутого соседа.
    pub fn detachEntity(self: *Self, em: *EntityManager, entity: EntityID) void {
        const rec = em.getRecord(entity) orelse return;
        if (!rec.isAssigned()) return;

        if (self.get(rec.archetype_idx).swapRemoveRow(rec.row_idx)) |moved| {
            em.getRecord(moved).?.row_idx = rec.row_idx;
        }
    }
};

test "ArchetypeStore: edges, reverse index, and entity migration" {
    const Pos = extern struct { x: f32, y: f32 };
    const Vel = extern struct { vx: f32, vy: f32 };
    const Marker = struct {};

    const gpa = std.testing.allocator;
    var reg: ComponentRegistry = .init(3);
    defer reg.deinit(gpa);

    const pos_id = try reg.register(gpa, Pos);
    const vel_id = try reg.register(gpa, Vel);
    const marker_id = try reg.register(gpa, Marker);

    var em: EntityManager = .init(3);
    defer em.deinit(gpa);

    var store: ArchetypeStore = try .init(gpa, 3);
    defer store.deinit(gpa);

    const e1 = try em.spawn(gpa);
    try store.attachEmptyEntity(gpa, &em, e1);
    store.get(0).setTagMask(em.getRecord(e1).?.row_idx, 0xAA);

    const p1: Pos = .{ .x = 12.5, .y = -4.0 };
    try store.migrateAddComponent(gpa, &reg, &em, e1, pos_id, @ptrCast(&p1));
    try store.migrateAddComponent(gpa, &reg, &em, e1, marker_id, null);

    const v1: Vel = .{ .vx = 1.0, .vy = 2.0 };
    try store.migrateAddComponent(gpa, &reg, &em, e1, vel_id, @ptrCast(&v1));

    try std.testing.expectEqual(@as(usize, 3), store.getArchetypesWith(pos_id).len);
    try std.testing.expect(store.getConst(0).add_edges.contains(pos_id.id));

    const rec1 = em.getRecord(e1).?;
    const arch1 = store.get(rec1.archetype_idx);
    try std.testing.expectEqual(@as(u64, 0xAA), arch1.getTagMask(rec1.row_idx));
    const got_pos: *Pos = @ptrCast(@alignCast(arch1.getRawComponent(pos_id, rec1.row_idx).?));
    try std.testing.expectEqual(@as(f32, 12.5), got_pos.x);

    try store.migrateRemoveComponent(gpa, &reg, &em, e1, pos_id);
    const rec2 = em.getRecord(e1).?;
    const arch2 = store.get(rec2.archetype_idx);
    try std.testing.expect(!arch2.hasComponent(pos_id));
    const got_vel: *Vel = @ptrCast(@alignCast(arch2.getRawComponent(vel_id, rec2.row_idx).?));
    try std.testing.expectEqual(@as(f32, 2.0), got_vel.vy);
}

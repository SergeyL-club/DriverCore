const mod = @import("root.zig");

const EntityID = mod.EntityID;
const Layout = mod.Layout;

/// C-ABI буфер отложенных команд над `World`.
pub const CommandsApi = extern struct {
    pub const Self = @This();

    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = extern struct {
        spawn: *const fn (ctx: ?*anyopaque) callconv(.c) bool,
        destroy: *const fn (ctx: ?*anyopaque, entity: EntityID) callconv(.c) bool,
        addLast: *const fn (
            ctx: ?*anyopaque,
            name_ptr: [*]const u8,
            name_len: usize,
            layout: Layout,
            data_ptr: ?[*]const u8,
            data_len: usize,
        ) callconv(.c) bool,
        add: *const fn (
            ctx: ?*anyopaque,
            entity: EntityID,
            name_ptr: [*]const u8,
            name_len: usize,
            layout: Layout,
            data_ptr: ?[*]const u8,
            data_len: usize,
        ) callconv(.c) bool,
        remove: *const fn (ctx: ?*anyopaque, entity: EntityID, name_ptr: [*]const u8, name_len: usize) callconv(.c) bool,
    };

    /// Ставит создание сущности; дальнейшие `addLast` идут в неё.
    pub fn spawn(self: Self) bool {
        return self.vtable.spawn(self.ctx);
    }

    /// Ставит удаление `entity` на ближайшем барьере.
    pub fn destroy(self: Self, entity: EntityID) bool {
        return self.vtable.destroy(self.ctx, entity);
    }

    /// Добавляет компонент `Target` к последней созданной сущности.
    pub fn addLast(self: Self, comptime Target: type, value: Target) bool {
        const name = @typeName(Target);
        const bytes: [*]const u8 = @ptrCast(&value);
        return self.vtable.addLast(self.ctx, name.ptr, name.len, .from(Target), bytes, @sizeOf(Target));
    }

    /// Добавляет компонент `Target` к существующей `entity`.
    pub fn add(self: Self, entity: EntityID, comptime Target: type, value: Target) bool {
        const name = @typeName(Target);
        const bytes: [*]const u8 = @ptrCast(&value);
        return self.vtable.add(self.ctx, entity, name.ptr, name.len, .from(Target), bytes, @sizeOf(Target));
    }

    /// Снимает компонент `Target` с `entity`.
    pub fn remove(self: Self, entity: EntityID, comptime Target: type) bool {
        const name = @typeName(Target);
        return self.vtable.remove(self.ctx, entity, name.ptr, name.len);
    }
};

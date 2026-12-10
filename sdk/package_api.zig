/// C-ABI запрос на загрузку/выгрузку доп. пакетов из `game`.
pub const PackagesApi = extern struct {
    pub const Self = @This();

    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = extern struct {
        requestLoad: *const fn (ctx: ?*anyopaque, path_ptr: [*]const u8, path_len: usize) callconv(.c) bool,
        requestUnload: *const fn (ctx: ?*anyopaque, name_ptr: [*]const u8, name_len: usize) callconv(.c) bool,
        requestReload: *const fn (ctx: ?*anyopaque, name_ptr: [*]const u8, name_len: usize) callconv(.c) bool,
    };

    /// Ставит пакет `name` в очередь перезагрузки ядра.
    pub fn reload(self: Self, name: []const u8) bool {
        return self.vtable.requestReload(self.ctx, name.ptr, name.len);
    }

    /// Ставит путь `path` в очередь загрузки ядра.
    pub fn load(self: Self, path: []const u8) bool {
        return self.vtable.requestLoad(self.ctx, path.ptr, path.len);
    }

    /// Ставит пакет `name` в очередь выгрузки ядра.
    pub fn unload(self: Self, name: []const u8) bool {
        return self.vtable.requestUnload(self.ctx, name.ptr, name.len);
    }
};

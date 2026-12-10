/// C-ABI управление жизненным циклом приложения.
pub const AppApi = extern struct {
    pub const Self = @This();

    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = extern struct {
        requestQuit: *const fn (ctx: ?*anyopaque) callconv(.c) void,
    };

    /// Запрашивает выход на ближайшем барьере ядра.
    pub fn quit(self: Self) void {
        self.vtable.requestQuit(self.ctx);
    }
};

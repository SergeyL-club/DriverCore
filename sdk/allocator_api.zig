const std = @import("std");

const Alignment = std.mem.Alignment;
const Allocator = std.mem.Allocator;

/// C-ABI обёртка над `std.mem.Allocator` для пакетов.
pub const AllocatorApi = extern struct {
    pub const Self = @This();

    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = extern struct {
        alloc: *const fn (ctx: ?*anyopaque, len: usize, log2_align: u8, ret_addr: usize) callconv(.c) ?[*]u8,
        resize: *const fn (ctx: ?*anyopaque, buf_ptr: [*]u8, buf_len: usize, log2_align: u8, new_len: usize, ret_addr: usize) callconv(.c) bool,
        remap: *const fn (ctx: ?*anyopaque, buf_ptr: [*]u8, buf_len: usize, log2_align: u8, new_len: usize, ret_addr: usize) callconv(.c) ?[*]u8,
        free: *const fn (ctx: ?*anyopaque, buf_ptr: [*]u8, buf_len: usize, log2_align: u8, ret_addr: usize) callconv(.c) void,
    };

    const zig_vtable: Allocator.VTable = .{
        .alloc = zigAlloc,
        .resize = zigResize,
        .remap = zigRemap,
        .free = zigFree,
    };

    /// Собирает `AllocatorApi` из `gpa: *Allocator`.
    pub fn fromPtr(gpa: *Allocator) Self {
        return .{ .ctx = gpa, .vtable = &host_vtable };
    }

    /// Возвращает обычный `std.mem.Allocator` внутри пакета.
    pub fn stdAllocator(self: *const Self) Allocator {
        return .{
            .ptr = @constCast(self),
            .vtable = &zig_vtable,
        };
    }

    const host_vtable: VTable = .{
        .alloc = hostAlloc,
        .resize = hostResize,
        .remap = hostRemap,
        .free = hostFree,
    };

    fn hostAlloc(raw: ?*anyopaque, len: usize, log2_align: u8, ret_addr: usize) callconv(.c) ?[*]u8 {
        const gpa: *Allocator = @ptrCast(@alignCast(raw.?));
        return gpa.rawAlloc(len, @enumFromInt(log2_align), ret_addr);
    }

    fn hostResize(raw: ?*anyopaque, buf_ptr: [*]u8, buf_len: usize, log2_align: u8, new_len: usize, ret_addr: usize) callconv(.c) bool {
        const gpa: *Allocator = @ptrCast(@alignCast(raw.?));
        return gpa.rawResize(buf_ptr[0..buf_len], @enumFromInt(log2_align), new_len, ret_addr);
    }

    fn hostRemap(raw: ?*anyopaque, buf_ptr: [*]u8, buf_len: usize, log2_align: u8, new_len: usize, ret_addr: usize) callconv(.c) ?[*]u8 {
        const gpa: *Allocator = @ptrCast(@alignCast(raw.?));
        return gpa.rawRemap(buf_ptr[0..buf_len], @enumFromInt(log2_align), new_len, ret_addr);
    }

    fn hostFree(raw: ?*anyopaque, buf_ptr: [*]u8, buf_len: usize, log2_align: u8, ret_addr: usize) callconv(.c) void {
        const gpa: *Allocator = @ptrCast(@alignCast(raw.?));
        gpa.rawFree(buf_ptr[0..buf_len], @enumFromInt(log2_align), ret_addr);
    }

    fn zigAlloc(raw: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *const Self = @ptrCast(@alignCast(raw));
        return self.vtable.alloc(self.ctx, len, @intFromEnum(alignment), ret_addr);
    }

    fn zigResize(raw: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *const Self = @ptrCast(@alignCast(raw));
        return self.vtable.resize(self.ctx, memory.ptr, memory.len, @intFromEnum(alignment), new_len, ret_addr);
    }

    fn zigRemap(raw: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *const Self = @ptrCast(@alignCast(raw));
        return self.vtable.remap(self.ctx, memory.ptr, memory.len, @intFromEnum(alignment), new_len, ret_addr);
    }

    fn zigFree(raw: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *const Self = @ptrCast(@alignCast(raw));
        self.vtable.free(self.ctx, memory.ptr, memory.len, @intFromEnum(alignment), ret_addr);
    }
};

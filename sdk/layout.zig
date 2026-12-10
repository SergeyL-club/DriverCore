const std = @import("std");

const assert = std.debug.assert;
const math = std.math;
const Writer = std.Io.Writer;

/// Описание размера и выравнивания типа в памяти.
pub const Layout = extern struct {
    pub const Self = @This();

    /// Размер типа в байтах (`@sizeOf`).
    size: usize,
    /// Выравнивание типа в байтах (`@alignOf`, степень двойки).
    alignment: usize,

    /// Пустой layout нулевого размера.
    pub const empty: Self = .{
        .size = 0,
        .alignment = 1,
    };

    /// Вычисляет `Layout` для типа `Element`.
    pub fn from(comptime Element: type) Self {
        return .{
            .size = @sizeOf(Element),
            .alignment = @max(@alignOf(Element), 1),
        };
    }

    /// Шаг между соседними элементами с учётом выравнивания.
    pub inline fn stride(self: Self) usize {
        assert(math.isPowerOfTwo(self.alignment));
        if (self.size == 0) return 0;
        return std.mem.alignForward(usize, self.size, self.alignment);
    }

    /// Проверяет точное совпадение размера и выравнивания.
    pub inline fn eql(self: Self, other: Self) bool {
        return self.size == other.size and self.alignment == other.alignment;
    }

    /// Форматирует layout для вывода через `{f}`.
    pub fn format(self: Self, writer: *Writer) Writer.Error!void {
        try writer.print("Layout(size={d}, align={d})", .{ self.size, self.alignment });
    }
};

test "Layout: stride, equality, and format" {
    const Padded = extern struct {
        vec: @Vector(4, f32),
        flag: u8,
    };
    const Zst = struct {};

    const padded: Layout = .from(Padded);
    try std.testing.expectEqual(@as(usize, 16), padded.alignment);
    try std.testing.expectEqual(@as(usize, 32), padded.stride());
    try std.testing.expect(padded.eql(.from(Padded)));
    try std.testing.expect(!padded.eql(.from(u32)));

    const zst: Layout = .from(Zst);
    try std.testing.expectEqual(@as(usize, 0), zst.stride());

    var buf: [64]u8 = undefined;
    var writer: Writer = .fixed(&buf);
    try writer.print("{f}", .{Layout.from(u64)});
    try std.testing.expectEqualStrings("Layout(size=8, align=8)", writer.buffered());
}

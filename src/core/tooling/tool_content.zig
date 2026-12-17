const std = @import("std");
const image_data = @import("../images/image_data.zig");

/// Move supported images into the typed result and strip all inline media from the text projection.
/// The JSON values belong to the parsed response arena.
pub fn projectMediaForText(alloc: std.mem.Allocator, content: *std.json.Value, images: *image_data.ImageList) std.mem.Allocator.Error!void {
    if (content.* != .array) return;
    for (content.array.items) |*item| {
        if (item.* != .object) continue;
        const kind = item.object.get("type") orelse continue;
        if (kind != .string) continue;
        if (std.mem.eql(u8, kind.string, "image") or std.mem.eql(u8, kind.string, "audio")) {
            try projectBlock(alloc, item, "data", std.mem.eql(u8, kind.string, "image"), images);
        } else if (std.mem.eql(u8, kind.string, "resource")) {
            const resource = item.object.getPtr("resource") orelse continue;
            if (resource.* == .object and resource.object.contains("blob"))
                try projectBlock(alloc, resource, "blob", true, images);
        }
    }
}

fn projectBlock(alloc: std.mem.Allocator, block: *std.json.Value, field: []const u8, allow_image: bool, images: *image_data.ImageList) std.mem.Allocator.Error!void {
    const data = block.object.get(field);
    _ = block.object.swapRemove(field);
    const mime = block.object.get("mimeType");
    const accepted = accepted: {
        if (!allow_image or mime == null or mime.? != .string or data == null or data.? != .string or !image_data.supportedMediaType(mime.?.string)) break :accepted false;
        images.append(data.?.string, mime.?.string) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :accepted false,
        };
        break :accepted true;
    };
    try block.object.put(alloc, "delivery", .{ .string = if (accepted) "image content" else "media omitted" });
}

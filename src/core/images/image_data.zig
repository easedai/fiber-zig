const std = @import("std");
const attachments = @import("image_attachments.zig");
const types = @import("../shared/types.zig");
const Allocator = std.mem.Allocator;

pub const max_encoded_image_bytes: usize = 5 * 1024 * 1024;
pub const max_result_frame_bytes: usize = 8 * 1024 * 1024;
pub const max_tool_images: usize = 8;
pub const Error = Allocator.Error || error{ InvalidImage, ImageLimitExceeded, UnsupportedImageType };

/// Owns validated images until take transfers them to the result owner.
pub const ImageList = struct {
    alloc: Allocator,
    items: std.ArrayList(types.ToolImage) = .empty,
    encoded_bytes: usize = 0,

    pub fn deinit(self: *ImageList) void {
        for (self.items.items) |item| {
            self.alloc.free(item.data);
            self.alloc.free(item.mime_type);
        }
        self.items.deinit(self.alloc);
    }

    pub fn append(self: *ImageList, data: []const u8, mime_type: []const u8) Error!void {
        if (self.items.items.len >= max_tool_images or data.len > max_result_frame_bytes -| self.encoded_bytes) return error.ImageLimitExceeded;
        try validateImage(self.alloc, data, mime_type);
        const owned_data = try self.alloc.dupe(u8, data);
        errdefer self.alloc.free(owned_data);
        const owned_type = try self.alloc.dupe(u8, mime_type);
        errdefer self.alloc.free(owned_type);
        try self.items.append(self.alloc, .{ .data = owned_data, .mime_type = owned_type });
        self.encoded_bytes += data.len;
    }

    pub fn take(self: *ImageList) Allocator.Error![]types.ToolImage {
        const images = try self.items.toOwnedSlice(self.alloc);
        self.encoded_bytes = 0;
        return images;
    }
};

pub fn parseToolImages(alloc: Allocator, content: []const std.json.Value) Error![]types.ToolImage {
    var images = ImageList{ .alloc = alloc };
    defer images.deinit();
    for (content) |item| {
        if (item != .object) continue;
        const kind = item.object.get("type") orelse continue;
        if (kind != .string) continue;
        const embedded = std.mem.eql(u8, kind.string, "resource");
        if (!embedded and !std.mem.eql(u8, kind.string, "image")) continue;
        const block = if (embedded) item.object.get("resource") orelse continue else item;
        if (block != .object) continue;
        const data = block.object.get(if (embedded) "blob" else "data") orelse continue;
        const mime_type = block.object.get("mimeType") orelse continue;
        if (data != .string or mime_type != .string or !supportedMediaType(mime_type.string)) continue;
        images.append(data.string, mime_type.string) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
    }
    return images.take();
}

pub fn supportedMediaType(mime_type: []const u8) bool {
    for ([_][]const u8{ "image/png", "image/jpeg", "image/gif", "image/webp" }) |supported| {
        if (std.mem.eql(u8, mime_type, supported)) return true;
    }
    return false;
}

pub fn validateImage(alloc: Allocator, encoded: []const u8, mime_type: []const u8) Error!void {
    if (encoded.len == 0 or encoded.len > max_encoded_image_bytes) return error.ImageLimitExceeded;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return error.InvalidImage;
    const bytes = try alloc.alloc(u8, size);
    defer alloc.free(bytes);
    decoder.decode(bytes, encoded) catch return error.InvalidImage;
    const detected = attachments.detectMediaTypeFromBytes(bytes) orelse return error.UnsupportedImageType;
    if (!std.mem.eql(u8, detected, mime_type) or !attachments.hasImageDimensions(bytes)) return error.InvalidImage;
    if (std.mem.eql(u8, detected, "image/png")) {
        if (!hasCompletePngChunks(bytes)) return error.InvalidImage;
    } else if (std.mem.eql(u8, detected, "image/jpeg")) {
        if (!std.mem.endsWith(u8, bytes, "\xff\xd9")) return error.InvalidImage;
    } else if (std.mem.eql(u8, detected, "image/gif")) {
        if (bytes[bytes.len - 1] != 0x3b) return error.InvalidImage;
    } else if (std.mem.readInt(u32, bytes[4..8], .little) != bytes.len - 8) return error.InvalidImage;
}

// Dimensions alone can be read from a truncated PNG header. Walk the bounded
// chunks without expanding pixel data, verifying both their extent and CRC.
fn hasCompletePngChunks(bytes: []const u8) bool {
    var offset: usize = 8;
    var has_image_data = false;
    while (bytes.len - offset >= 12) {
        const length = std.mem.readInt(u32, bytes[offset..][0..4], .big);
        if (length > bytes.len - offset - 12) return false;
        const chunk = bytes[offset + 4 .. offset + 8 + length];
        const crc = std.mem.readInt(u32, bytes[offset + 8 + length ..][0..4], .big);
        if (std.hash.Crc32.hash(chunk) != crc) return false;
        offset += 12 + length;
        if (std.mem.eql(u8, chunk[0..4], "IDAT")) has_image_data = has_image_data or length > 0;
        if (std.mem.eql(u8, chunk[0..4], "IEND")) return length == 0 and offset == bytes.len and has_image_data;
    }
    return false;
}

test "tool images validate data and declared media type" {
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAADUlEQVR4nGP4zwAE/wEHAAH/4iOeWQAAAABJRU5ErkJggg==";
    try validateImage(std.testing.allocator, png, "image/png");
    try std.testing.expectError(error.InvalidImage, validateImage(std.testing.allocator, "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=", "image/png"));
    try std.testing.expectError(error.InvalidImage, validateImage(std.testing.allocator, png, "image/jpeg"));
    try std.testing.expectError(error.InvalidImage, validateImage(std.testing.allocator, "not base64", "image/png"));
}

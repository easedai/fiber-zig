const std = @import("std");
const stream_provider = @import("../core/agent/stream_provider.zig");
const model_provider = @import("../core/config/model_provider.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const types = @import("../core/shared/types.zig");
const image_attachments = @import("../core/images/image_attachments.zig");

pub const ReplayLimits = struct {
    tool_calls: usize,
    tool_identity_bytes: usize,
    tool_arguments_bytes: usize,
    provider_state_bytes: usize,
};

pub fn writeInput(
    writer: *std.Io.Writer,
    alloc: std.mem.Allocator,
    messages: []const types.ChatMessage,
    verified_images: ?[]const image_attachments.VerifiedSnapshot,
    limits: ReplayLimits,
) !void {
    // The Responses wire contract keys function_call and function_call_output
    // items by provider call id. Fiber-owned tool calls carry a minted item id
    // in `id` with the provider id beside it in `provider_id`, so map each
    // item id back to its wire id before serializing (tool results link by
    // item id and resolve through the same map).
    var wire_ids = std.StringHashMap([]const u8).init(alloc);
    defer wire_ids.deinit();
    for (messages) |message| {
        if (message.role != .assistant) continue;
        for (message.tool_calls) |tool_call| {
            wire_ids.put(tool_call.id, tool_call.provider_id orelse tool_call.id) catch
                return error.OutOfMemory;
        }
    }

    var first = true;
    for (messages, 0..) |message, message_index| {
        switch (message.role) {
            .system => continue,
            .user => {
                try writeComma(writer, &first);
                try writer.writeAll("{\"role\":\"user\",\"content\":[");
                var first_part = true;
                if (message.content) |content| if (content.len > 0) {
                    try writer.writeAll("{\"type\":\"input_text\",\"text\":");
                    try std.json.Stringify.value(content, .{}, writer);
                    try writer.writeByte('}');
                    first_part = false;
                };
                // Only the final message's attachments may be replaced by
                // verified current-turn images; every other message always
                // rehydrates its own history attachments (or their notices).
                if (verified_images) |images| {
                    if (message_index == messages.len - 1) {
                        for (images) |image| {
                            if (!first_part) try writer.writeByte(',');
                            try writeInputImage(writer, alloc, image);
                            first_part = false;
                        }
                    } else {
                        try writeResumedHistoryImages(writer, alloc, message.images, &first_part);
                    }
                } else {
                    try writeResumedHistoryImages(writer, alloc, message.images, &first_part);
                }
                try writer.writeAll("]}");
            },
            .assistant => {
                try validateReplayMessage(message, limits);
                if (message.provider_state_json) |state_json| {
                    var state = std.json.parseFromSlice(std.json.Value, alloc, state_json, .{}) catch
                        return error.InvalidProviderState;
                    defer state.deinit();
                    if (state.value != .array) return error.InvalidProviderState;
                    for (state.value.array.items) |item| {
                        if (item != .object) return error.InvalidProviderState;
                        try writeComma(writer, &first);
                        try std.json.Stringify.value(item, .{}, writer);
                    }
                }
                if (message.content) |content| if (content.len > 0) {
                    try writeComma(writer, &first);
                    try writer.writeAll("{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":");
                    try std.json.Stringify.value(content, .{}, writer);
                    try writer.writeAll(",\"annotations\":[]}]}");
                };
                for (message.tool_calls) |call| {
                    try writeComma(writer, &first);
                    try writer.writeAll("{\"type\":\"function_call\",\"call_id\":");
                    try std.json.Stringify.value(call.provider_id orelse call.id, .{}, writer);
                    try writer.writeAll(",\"name\":");
                    try std.json.Stringify.value(call.name, .{}, writer);
                    try writer.writeAll(",\"arguments\":");
                    try std.json.Stringify.value(call.arguments_json, .{}, writer);
                    try writer.writeByte('}');
                }
            },
            .tool => {
                try writeComma(writer, &first);
                try writer.writeAll("{\"type\":\"function_call_output\",\"call_id\":");
                const wire_id = if (message.tool_call_id) |item_id| wire_ids.get(item_id) else null;
                try std.json.Stringify.value(wire_id orelse message.tool_call_id orelse "", .{}, writer);
                try writer.writeAll(",\"output\":");
                const tool_images = if (message.tool_result_memory) |memory| memory.tool_images else &.{};
                if (tool_images.len == 0) {
                    try std.json.Stringify.value(message.content orelse "", .{}, writer);
                } else {
                    const failed = message.tool_result_status == .failure;
                    const text = if (failed) try std.fmt.allocPrint(alloc, "Tool error: {s}", .{message.content orelse ""}) else message.content orelse "";
                    defer if (failed) alloc.free(text);
                    try writer.writeByte('[');
                    if (text.len > 0) {
                        try writer.writeAll("{\"type\":\"input_text\",\"text\":");
                        try std.json.Stringify.value(text, .{}, writer);
                        try writer.writeByte('}');
                    }
                    for (tool_images, 0..) |image, index| {
                        const url = try std.fmt.allocPrint(alloc, "data:{s};base64,{s}", .{ image.mime_type, image.data });
                        defer alloc.free(url);
                        if (index > 0 or text.len > 0) try writer.writeByte(',');
                        try writer.writeAll("{\"type\":\"input_image\",\"image_url\":");
                        try std.json.Stringify.value(url, .{}, writer);
                        try writer.writeByte('}');
                    }
                    try writer.writeByte(']');
                }
                try writer.writeByte('}');
            },
        }
    }
}

fn validateReplayMessage(message: types.ChatMessage, limits: ReplayLimits) !void {
    if (message.provider_state_json) |state_json| {
        if (state_json.len > limits.provider_state_bytes) return error.ProviderStateTooLarge;
    }
    if (message.tool_calls.len > limits.tool_calls) return error.ToolCallLimitExceeded;
    for (message.tool_calls) |call| {
        if (call.id.len == 0 or call.id.len > limits.tool_identity_bytes or
            call.name.len == 0 or call.name.len > limits.tool_identity_bytes)
        {
            return error.ToolCallLimitExceeded;
        }
        if (call.arguments_json.len > limits.tool_arguments_bytes) {
            return error.ToolArgumentsTooLarge;
        }
    }
}

/// Serializes already-prepared history attachments: verified bytes become
/// native image parts, unloadable snapshots become typed in-place notices.
fn writeResumedHistoryImages(
    writer: *std.Io.Writer,
    alloc: std.mem.Allocator,
    attachments: []const types.ImageAttachment,
    first_part: *bool,
) !void {
    for (attachments) |attachment| {
        var part = try image_attachments.prepareResumedImagePart(alloc, attachment);
        defer part.deinit(alloc);
        if (!first_part.*) try writer.writeByte(',');
        switch (part) {
            .image => |snapshot| try writeInputImage(writer, alloc, snapshot),
            .unavailable => |notice| try writeImageUnavailablePart(writer, alloc, notice),
        }
        first_part.* = false;
    }
}

fn writeImageUnavailablePart(
    writer: *std.Io.Writer,
    alloc: std.mem.Allocator,
    notice: image_attachments.ImageUnavailableNotice,
) !void {
    var inner: std.Io.Writer.Allocating = .init(alloc);
    defer inner.deinit();
    try image_attachments.writeImageUnavailableNoticeJson(&inner.writer, notice);
    try writer.writeAll("{\"type\":\"input_text\",\"text\":");
    try std.json.Stringify.value(inner.written(), .{}, writer);
    try writer.writeByte('}');
}

fn writeInputImage(
    writer: *std.Io.Writer,
    alloc: std.mem.Allocator,
    image: image_attachments.VerifiedSnapshot,
) !void {
    const encoded_len = std.base64.standard.Encoder.calcSize(image.bytes.len);
    const encoded = try alloc.alloc(u8, encoded_len);
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, image.bytes);
    try writer.writeAll("{\"type\":\"input_image\",\"detail\":\"auto\",\"image_url\":\"data:");
    try writer.writeAll(image.media_type);
    try writer.writeAll(";base64,");
    try writer.writeAll(encoded);
    try writer.writeAll("\"}");
}

fn writeComma(writer: *std.Io.Writer, first: *bool) !void {
    if (!first.*) try writer.writeByte(',');
    first.* = false;
}

/// Serializes the provider-neutral function tool selection into the Responses
/// API shape. Provider-executed tools remain owned by their concrete provider.
pub fn writeTools(
    writer: *std.Io.Writer,
    alloc: std.mem.Allocator,
    tools: stream_provider.ToolSelection,
) !usize {
    var count: usize = 0;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(",\"tools\":[");

    for (tools.advertised_names) |name| {
        const tool = tools.advertisedFunction(name) orelse continue;
        if (count > 0) try out.writer.writeByte(',');
        try writeFunctionTool(
            &out.writer,
            alloc,
            tool.name,
            tool.description,
            .{ .static = tool.input_schema },
        );
        count += 1;
    }
    for (tools.additional_functions) |tool| {
        if (containsName(tools.advertised_names, tool.name)) continue;
        if (count > 0) try out.writer.writeByte(',');
        try writeFunctionTool(
            &out.writer,
            alloc,
            tool.name,
            tool.description,
            .{ .static = tool.input_schema },
        );
        count += 1;
    }
    for (tools.selected_dynamic) |tool| {
        if (containsName(tools.advertised_names, tool.name)) continue;
        if (count > 0) try out.writer.writeByte(',');
        try writeFunctionTool(
            &out.writer,
            alloc,
            tool.name,
            tool.description,
            .{ .dynamic = tool.input_schema },
        );
        count += 1;
    }
    try out.writer.writeByte(']');
    if (count > 0) try writer.writeAll(out.written());
    return count;
}

pub const StreamLimits = struct {
    aggregate_bytes: usize,
    count_json_bytes: bool = true,
    events: usize,
    tool_calls: usize,
    tool_identity_bytes: usize,
    tool_arguments_bytes: usize,
    provider_state_bytes: usize,
};

pub const StreamCallbacks = struct {
    context: *anyopaque,
    on_content: stream_provider.StreamCallback,
    on_tool_start: ?stream_provider.ToolStartCallback = null,
    on_reasoning: ?stream_provider.StreamCallback = null,
    on_tool_input: ?stream_provider.StreamCallback = null,
};

const ToolAccumulator = struct {
    output_index: i64,
    id: []u8,
    name: []u8,
    arguments: std.ArrayList(u8) = .empty,
    arguments_finalized: bool = false,

    fn deinit(self: *ToolAccumulator, alloc: std.mem.Allocator) void {
        alloc.free(self.id);
        alloc.free(self.name);
        self.arguments.deinit(alloc);
        self.* = undefined;
    }
};

const ReasoningAccumulator = struct {
    output_index: i64,
    item_id: []u8,

    fn deinit(self: *ReasoningAccumulator, alloc: std.mem.Allocator) void {
        alloc.free(self.item_id);
        self.* = undefined;
    }
};

pub const Reducer = struct {
    content: std.ArrayList(u8) = .empty,
    provider_state: std.Io.Writer.Allocating,
    provider_state_count: usize = 0,
    tools: std.ArrayList(ToolAccumulator) = .empty,
    /// Fiber-minted id of the streaming assistant message, shared by text
    /// deltas, refusal deltas, and the synthesized done-fallback. Minted when
    /// the message item first appears, before anything is emitted about it.
    message_item_id: ?[]u8 = null,
    /// Fiber-minted reasoning ids, one per provider output item, mirroring
    /// the tool accumulator keying.
    reasoning_items: std.ArrayList(ReasoningAccumulator) = .empty,
    finish_reason: ?types.ProviderFinishReason = null,
    usage: types.Usage = .{},
    generation_id: ?[]u8 = null,
    terminal_seen: bool = false,
    saw_content_delta: bool = false,
    event_count: usize = 0,
    aggregate_bytes: usize = 0,

    pub fn init(alloc: std.mem.Allocator) Reducer {
        return .{ .provider_state = .init(alloc) };
    }

    pub fn deinit(self: *Reducer, alloc: std.mem.Allocator) void {
        self.content.deinit(alloc);
        self.provider_state.deinit();
        for (self.tools.items) |*tool| tool.deinit(alloc);
        self.tools.deinit(alloc);
        if (self.message_item_id) |item_id| alloc.free(item_id);
        for (self.reasoning_items.items) |*reasoning| reasoning.deinit(alloc);
        self.reasoning_items.deinit(alloc);
        if (self.generation_id) |id| alloc.free(id);
        self.* = undefined;
    }

    /// Reduces one decoded SSE data payload. Returns true after a terminal
    /// Responses event so the framing reader can stop without consuming more.
    pub fn applyJson(
        self: *Reducer,
        alloc: std.mem.Allocator,
        json_text: []const u8,
        callbacks: StreamCallbacks,
        cancel_flag: *std.atomic.Value(bool),
        content_capture_limit: ?usize,
        limits: StreamLimits,
    ) !bool {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        self.event_count = try checkedAccumulatedSize(self.event_count, 1, limits.events);
        if (limits.count_json_bytes) {
            self.aggregate_bytes = try checkedAccumulatedSize(
                self.aggregate_bytes,
                json_text.len,
                limits.aggregate_bytes,
            );
        }
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, json_text, .{}) catch
            return error.InvalidEvent;
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const event_type = stringField(parsed.value.object, "type") orelse return false;

        if (std.mem.eql(u8, event_type, "response.output_item.added")) {
            const output_index = integerField(parsed.value.object, "output_index") orelse return false;
            const item = parsed.value.object.get("item") orelse return false;
            if (item != .object) return false;
            const item_type = stringField(item.object, "type") orelse return false;
            if (std.mem.eql(u8, item_type, "function_call")) {
                const call_id = stringField(item.object, "call_id") orelse return false;
                const name = stringField(item.object, "name") orelse return false;
                if (findTool(self.tools.items, output_index) == null) {
                    try appendTool(alloc, &self.tools, output_index, call_id, name, limits);
                    if (callbacks.on_tool_start) |callback| {
                        callback(callbacks.context, call_id, name, null);
                    }
                }
            } else if (std.mem.eql(u8, item_type, "message")) {
                _ = try self.ensureMessageItemId(alloc);
            } else if (std.mem.eql(u8, item_type, "reasoning")) {
                _ = try self.ensureReasoningItemId(alloc, output_index);
            }
        } else if (std.mem.eql(u8, event_type, "response.output_text.delta") or
            std.mem.eql(u8, event_type, "response.refusal.delta"))
        {
            const delta = stringField(parsed.value.object, "delta") orelse return false;
            self.saw_content_delta = true;
            const item_id = try self.ensureMessageItemId(alloc);
            // The message id is stream-scoped first-wins, so the runtime
            // needs no index for content.
            callbacks.on_content(callbacks.context, item_id, delta, null);
            try appendCaptured(alloc, &self.content, delta, content_capture_limit);
        } else if (std.mem.eql(u8, event_type, "response.reasoning_summary_text.delta") or
            std.mem.eql(u8, event_type, "response.reasoning_text.delta"))
        {
            const delta = stringField(parsed.value.object, "delta") orelse return false;
            const output_index = integerField(parsed.value.object, "output_index");
            const item_id = try self.reasoningIdForDelta(alloc, output_index);
            if (callbacks.on_reasoning) |callback| callback(callbacks.context, item_id, delta, output_index);
        } else if (std.mem.eql(u8, event_type, "response.reasoning_summary_part.done")) {
            const output_index = integerField(parsed.value.object, "output_index");
            const item_id = try self.reasoningIdForDelta(alloc, output_index);
            if (callbacks.on_reasoning) |callback| callback(callbacks.context, item_id, "\n\n", output_index);
        } else if (std.mem.eql(u8, event_type, "response.function_call_arguments.delta")) {
            const output_index = integerField(parsed.value.object, "output_index") orelse return false;
            const delta = stringField(parsed.value.object, "delta") orelse return false;
            const index = findTool(self.tools.items, output_index) orelse return false;
            try appendToolArguments(alloc, &self.tools.items[index].arguments, delta, limits.tool_arguments_bytes);
            if (callbacks.on_tool_input) |callback| callback(callbacks.context, "", delta, output_index);
        } else if (std.mem.eql(u8, event_type, "response.function_call_arguments.done")) {
            const output_index = integerField(parsed.value.object, "output_index") orelse return false;
            const arguments = stringField(parsed.value.object, "arguments") orelse return false;
            const index = findTool(self.tools.items, output_index) orelse return false;
            try finalizeToolArguments(
                alloc,
                &self.tools.items[index],
                arguments,
                limits.tool_arguments_bytes,
                callbacks,
                output_index,
            );
        } else if (std.mem.eql(u8, event_type, "response.output_item.done")) {
            const output_index = integerField(parsed.value.object, "output_index") orelse return false;
            const item = parsed.value.object.get("item") orelse return false;
            if (item != .object) return false;
            const item_type = stringField(item.object, "type") orelse return false;
            if (std.mem.eql(u8, item_type, "function_call")) {
                if (findTool(self.tools.items, output_index)) |index| {
                    if (stringField(item.object, "arguments")) |arguments| {
                        try finalizeToolArguments(
                            alloc,
                            &self.tools.items[index],
                            arguments,
                            limits.tool_arguments_bytes,
                            callbacks,
                            output_index,
                        );
                    }
                }
            } else if (std.mem.eql(u8, item_type, "reasoning") and
                stringField(item.object, "encrypted_content") != null)
            {
                var encoded: std.Io.Writer.Allocating = .init(alloc);
                defer encoded.deinit();
                try std.json.Stringify.value(item, .{}, &encoded.writer);
                const separators: usize = if (self.provider_state_count == 0) 2 else 1;
                const encoded_size = try checkedAccumulatedSize(
                    encoded.written().len,
                    separators,
                    limits.provider_state_bytes,
                );
                _ = try checkedAccumulatedSize(
                    self.provider_state.written().len,
                    encoded_size,
                    limits.provider_state_bytes,
                );
                if (self.provider_state_count == 0) {
                    try self.provider_state.writer.writeByte('[');
                } else {
                    try self.provider_state.writer.writeByte(',');
                }
                try self.provider_state.writer.writeAll(encoded.written());
                self.provider_state_count += 1;
            } else if (std.mem.eql(u8, item_type, "message") and !self.saw_content_delta) {
                if (item.object.get("content")) |parts| if (parts == .array) {
                    // Synthesized fallback for a message that never streamed a
                    // delta: it shares the streaming message's item.
                    const item_id = try self.ensureMessageItemId(alloc);
                    for (parts.array.items) |part| {
                        if (part != .object) continue;
                        const text = stringField(part.object, "text") orelse
                            stringField(part.object, "refusal") orelse continue;
                        callbacks.on_content(callbacks.context, item_id, text, null);
                        try appendCaptured(alloc, &self.content, text, content_capture_limit);
                    }
                };
            }
        } else if (std.mem.eql(u8, event_type, "response.completed") or
            std.mem.eql(u8, event_type, "response.done") or
            std.mem.eql(u8, event_type, "response.incomplete"))
        {
            const response_value = parsed.value.object.get("response") orelse return false;
            if (response_value != .object) return false;
            self.terminal_seen = true;
            self.finish_reason = finishReason(
                stringField(response_value.object, "status"),
                response_value.object,
                self.tools.items.len > 0,
            );
            self.usage = parseUsage(response_value.object);
            if (stringField(response_value.object, "id")) |id| {
                if (self.generation_id) |prior| alloc.free(prior);
                self.generation_id = try alloc.dupe(u8, id);
            }
            return true;
        } else if (std.mem.eql(u8, event_type, "response.failed") or
            std.mem.eql(u8, event_type, "error"))
        {
            return error.ResponseFailed;
        }
        return false;
    }

    /// Returns the streaming message's item id, minting it on first sight.
    /// First appearance wins, so a retried output item keeps the id the
    /// consumer already saw for this stream.
    fn ensureMessageItemId(self: *Reducer, alloc: std.mem.Allocator) ![]const u8 {
        if (self.message_item_id) |item_id| return item_id;
        const item_id = try types.generate_item_id(alloc);
        errdefer alloc.free(item_id);
        self.message_item_id = item_id;
        return item_id;
    }

    /// Returns the reasoning item id for an output index, minting it on
    /// first sight. One id per output index item.
    fn ensureReasoningItemId(self: *Reducer, alloc: std.mem.Allocator, output_index: i64) ![]const u8 {
        if (findReasoning(self.reasoning_items.items, output_index)) |index| {
            return self.reasoning_items.items[index].item_id;
        }
        const item_id = try types.generate_item_id(alloc);
        errdefer alloc.free(item_id);
        try self.reasoning_items.append(alloc, .{
            .output_index = output_index,
            .item_id = item_id,
        });
        return item_id;
    }

    /// Id carried beside a reasoning chunk. Deltas that name their output
    /// index resolve exactly; ones that do not (such as the summary-part
    /// separator) attribute to the most recent reasoning item, or to no
    /// item when none has appeared yet.
    fn reasoningIdForDelta(
        self: *Reducer,
        alloc: std.mem.Allocator,
        output_index: ?i64,
    ) ![]const u8 {
        if (output_index) |index| return self.ensureReasoningItemId(alloc, index);
        if (self.reasoning_items.items.len > 0) return self.reasoning_items.items[self.reasoning_items.items.len - 1].item_id;
        return &.{};
    }

    pub fn finish(
        self: *Reducer,
        alloc: std.mem.Allocator,
        cancel_flag: *std.atomic.Value(bool),
        limits: StreamLimits,
    ) !types.ModelCompletion {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (!self.terminal_seen) return error.StreamIncomplete;

        const owned_content = if (self.content.items.len > 0)
            try self.content.toOwnedSlice(alloc)
        else
            null;
        if (owned_content != null) self.content = .empty;
        errdefer if (owned_content) |value| alloc.free(value);
        const owned_provider_state = if (self.provider_state_count > 0) state: {
            try self.provider_state.writer.writeByte(']');
            if (self.provider_state.written().len > limits.provider_state_bytes) {
                return error.ResourceLimitExceeded;
            }
            break :state try self.provider_state.toOwnedSlice();
        } else null;
        errdefer if (owned_provider_state) |value| alloc.free(value);
        const owned_tools: []types.ToolCall = if (self.tools.items.len > 0)
            try alloc.alloc(types.ToolCall, self.tools.items.len)
        else
            &.{};
        errdefer if (owned_tools.len > 0) alloc.free(owned_tools);
        var initialized: usize = 0;
        errdefer for (owned_tools[0..initialized]) |call| {
            alloc.free(call.id);
            alloc.free(call.name);
            alloc.free(call.arguments_json);
        };
        for (self.tools.items, 0..) |*tool, index| {
            const arguments = if (tool.arguments.items.len > 0)
                try tool.arguments.toOwnedSlice(alloc)
            else
                try alloc.dupe(u8, "{}");
            tool.arguments = .empty;
            owned_tools[index] = .{
                .id = tool.id,
                .name = tool.name,
                .arguments_json = arguments,
                .argument_integrity = types.ToolArgumentIntegrity.classifySerialized(alloc, arguments) catch |err| {
                    alloc.free(arguments);
                    return err;
                },
            };
            tool.id = &.{};
            tool.name = &.{};
            initialized += 1;
        }
        // Allocate before taking ownership of the ids below: if this
        // fails the reducer still owns everything and deinit frees it.
        var owned_reasoning: [][]const u8 = if (self.reasoning_items.items.len > 0)
            try alloc.alloc([]const u8, self.reasoning_items.items.len)
        else
            &.{};
        errdefer if (owned_reasoning.len > 0) alloc.free(owned_reasoning);
        const generation_id = self.generation_id;
        self.generation_id = null;
        const message_item_id = self.message_item_id;
        self.message_item_id = null;
        for (self.reasoning_items.items, 0..) |*reasoning, index| {
            owned_reasoning[index] = reasoning.item_id;
            reasoning.item_id = &.{};
        }
        return .{
            .content = owned_content,
            .tool_calls = owned_tools,
            .message_item_id = message_item_id,
            .reasoning_item_ids = owned_reasoning,
            .generation_id = generation_id,
            .provider_state_json = owned_provider_state,
            .finish_reason = self.finish_reason orelse if (owned_tools.len > 0) .tool_calls else .stop,
            .usage = self.usage,
        };
    }
};

fn appendTool(
    alloc: std.mem.Allocator,
    tools: *std.ArrayList(ToolAccumulator),
    output_index: i64,
    call_id: []const u8,
    name: []const u8,
    limits: StreamLimits,
) !void {
    if (tools.items.len >= limits.tool_calls or
        call_id.len == 0 or call_id.len > limits.tool_identity_bytes or
        name.len == 0 or name.len > limits.tool_identity_bytes)
    {
        return error.ToolCallLimitExceeded;
    }
    const id = try alloc.dupe(u8, call_id);
    errdefer alloc.free(id);
    const owned_name = try alloc.dupe(u8, name);
    errdefer alloc.free(owned_name);
    try tools.append(alloc, .{
        .output_index = output_index,
        .id = id,
        .name = owned_name,
    });
}

fn finalizeToolArguments(
    alloc: std.mem.Allocator,
    tool: *ToolAccumulator,
    arguments: []const u8,
    maximum: usize,
    callbacks: StreamCallbacks,
    output_index: i64,
) !void {
    const buffered = tool.arguments.items;
    if (!tool.arguments_finalized) {
        if (std.mem.eql(u8, arguments, buffered)) {
            tool.arguments_finalized = true;
            return;
        }
        if (std.mem.startsWith(u8, arguments, buffered)) {
            const suffix = arguments[buffered.len..];
            try appendToolArguments(alloc, &tool.arguments, suffix, maximum);
            tool.arguments_finalized = true;
            if (suffix.len > 0) if (callbacks.on_tool_input) |callback| {
                callback(callbacks.context, "", suffix, output_index);
            };
            return;
        }
        tool.arguments.clearRetainingCapacity();
        try appendToolArguments(alloc, &tool.arguments, arguments, maximum);
        tool.arguments_finalized = true;
        return;
    }
    if (!std.mem.eql(u8, arguments, tool.arguments.items)) return error.ConflictingToolArguments;
}

fn appendToolArguments(
    alloc: std.mem.Allocator,
    arguments: *std.ArrayList(u8),
    delta: []const u8,
    maximum: usize,
) !void {
    _ = checkedAccumulatedSize(arguments.items.len, delta.len, maximum) catch
        return error.ToolArgumentsTooLarge;
    try arguments.appendSlice(alloc, delta);
}

pub fn checkedAccumulatedSize(current: usize, additional: usize, maximum: usize) !usize {
    const next = std.math.add(usize, current, additional) catch
        return error.ResourceLimitExceeded;
    if (next > maximum) return error.ResourceLimitExceeded;
    return next;
}

fn appendCaptured(
    alloc: std.mem.Allocator,
    content: *std.ArrayList(u8),
    delta: []const u8,
    limit: ?usize,
) !void {
    const remaining = if (limit) |maximum|
        maximum -| @min(maximum, content.items.len)
    else
        delta.len;
    try content.appendSlice(alloc, delta[0..@min(delta.len, remaining)]);
}

fn findTool(tools: []const ToolAccumulator, output_index: i64) ?usize {
    for (tools, 0..) |tool, index| if (tool.output_index == output_index) return index;
    return null;
}

fn findReasoning(items: []const ReasoningAccumulator, output_index: i64) ?usize {
    for (items, 0..) |item, index| if (item.output_index == output_index) return index;
    return null;
}

fn finishReason(
    status: ?[]const u8,
    response: std.json.ObjectMap,
    has_tools: bool,
) types.ProviderFinishReason {
    const value = status orelse return if (has_tools) .tool_calls else .stop;
    if (std.mem.eql(u8, value, "completed")) return if (has_tools) .tool_calls else .stop;
    if (std.mem.eql(u8, value, "incomplete")) {
        if (response.get("incomplete_details")) |details| if (details == .object) {
            if (stringField(details.object, "reason")) |reason| {
                if (std.mem.eql(u8, reason, "max_output_tokens")) return .length;
                if (std.mem.eql(u8, reason, "content_filter")) return .content_filter;
            }
        };
        return .provider_error;
    }
    if (std.mem.eql(u8, value, "failed") or std.mem.eql(u8, value, "cancelled")) {
        return .provider_error;
    }
    return if (has_tools) .tool_calls else .other;
}

fn parseUsage(response: std.json.ObjectMap) types.Usage {
    const value = response.get("usage") orelse return .{};
    if (value != .object) return .{};
    const input_details = value.object.get("input_tokens_details");
    const output_details = value.object.get("output_tokens_details");
    return .{
        .input_tokens = unsignedField(value.object, "input_tokens"),
        .output_tokens = unsignedField(value.object, "output_tokens"),
        .cache_read_tokens = nestedUnsignedField(
            input_details,
            "cached_tokens",
        ),
        .cache_write_tokens = nestedUnsignedField(
            input_details,
            "cache_write_tokens",
        ),
        .reasoning_tokens = nestedUnsignedField(
            output_details,
            "reasoning_tokens",
        ),
    };
}

fn nestedUnsignedField(value: ?std.json.Value, key: []const u8) ?u64 {
    const object = value orelse return null;
    if (object != .object) return null;
    return unsignedField(object.object, key);
}

/// Builds exact subscription metrics from a provider-neutral Responses usage
/// projection. The caller owns `model` in the returned value. A subscription
/// carries no per-request price, so the cost stays unknown (null) instead of
/// reading as free; token counts are still exact.
pub fn buildSubscriptionBilling(
    alloc: std.mem.Allocator,
    provider: model_provider.ProviderId,
    model: []const u8,
    created_at_ms: i64,
    usage: types.Usage,
) !?types.ProviderBilling {
    if (created_at_ms < 0) return null;
    const input_tokens = usage.input_tokens orelse return null;
    const output_tokens = usage.output_tokens orelse return null;
    const qualified_model = try std.fmt.allocPrint(
        alloc,
        "{s}/{s}",
        .{ @tagName(provider), model },
    );
    return .{
        .created_at_ms = created_at_ms,
        .model = qualified_model,
        .total_cost = null,
        .input_tokens = input_tokens,
        .output_tokens = output_tokens,
        .cache_read_tokens = boundedOptionalCounter(
            usage.cache_read_tokens,
            input_tokens,
            @as(u64, 0),
        ),
        .cache_write_tokens = boundedOptionalCounter(
            usage.cache_write_tokens,
            input_tokens,
            @as(u64, 0),
        ),
        .reasoning_tokens = boundedOptionalCounter(
            usage.reasoning_tokens,
            output_tokens,
            @as(?u64, null),
        ),
        .billable_web_search_calls = 0,
    };
}

fn boundedOptionalCounter(
    value: ?u64,
    parent_total: u64,
    fallback: anytype,
) @TypeOf(fallback) {
    const count = value orelse return fallback;
    if (count > parent_total) return fallback;
    return count;
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn integerField(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = object.get(key) orelse return null;
    if (value != .integer) return null;
    return value.integer;
}

fn unsignedField(object: std.json.ObjectMap, key: []const u8) ?u64 {
    const value = integerField(object, key) orelse return null;
    if (value < 0) return null;
    return @intCast(value);
}

const InputSchema = union(enum) {
    static: model_tool_schema.ObjectSchema,
    dynamic: std.json.Value,
};

fn writeFunctionTool(
    writer: *std.Io.Writer,
    alloc: std.mem.Allocator,
    name: []const u8,
    description: []const u8,
    input_schema: InputSchema,
) !void {
    if (name.len == 0) return error.InvalidToolSchema;
    try writer.writeAll("{\"type\":\"function\",\"name\":");
    try std.json.Stringify.value(name, .{}, writer);
    if (description.len > 0) {
        try writer.writeAll(",\"description\":");
        try model_tool_schema.writeCappedDescriptionJsonString(alloc, writer, description);
    }
    try writer.writeAll(",\"parameters\":");
    switch (input_schema) {
        .static => |schema| try model_tool_schema.writeObjectSchema(alloc, writer, schema),
        .dynamic => |schema| {
            if (schema != .object) return error.InvalidToolSchema;
            try std.json.Stringify.value(schema, .{}, writer);
        },
    }
    try writer.writeAll(",\"strict\":false}");
}

fn containsName(names: []const []const u8, expected: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, expected)) return true;
    return false;
}

test "Responses tools serialize typed static and dynamic functions once" {
    const Tool = @import("../core/tooling/tool_dispatch.zig").Tool;
    const Static = struct {
        fn decode(_: @import("../core/tooling/tool_dispatch.zig").DispatchContext, _: []const u8) @import("../core/tooling/tool_dispatch.zig").DispatchError!@import("../core/tooling/tool_dispatch.zig").DecodeResult {
            return error.InvalidToolArguments;
        }
        fn call(_: @import("../core/tooling/tool_dispatch.zig").DispatchContext, _: @import("../core/tooling/tool_dispatch.zig").ToolInput) @import("../core/tooling/tool_dispatch.zig").DispatchError!@import("../core/tooling/tool_dispatch.zig").ToolResult {
            return error.InvalidToolArguments;
        }
        fn readsOnly(_: @import("../core/tooling/tool_dispatch.zig").ToolInput) bool {
            return true;
        }
        fn irreversible(_: @import("../core/tooling/tool_dispatch.zig").ToolInput) bool {
            return false;
        }
    };
    const registered = [_]Tool{.{
        .name = "read_file",
        .description = "Read a file.",
        .model_schema = .{
            .name = "read_file",
            .description = "Read a file.",
            .input_schema = .{
                .properties = &.{.{ .name = "path", .json_type = .string }},
                .required = &.{"path"},
            },
        },
        .decode = Static.decode,
        .call = Static.call,
        .reads_only_fn = Static.readsOnly,
        .irreversible_fn = Static.irreversible,
    }};
    var dynamic_schema = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"}}}",
        .{},
    );
    defer dynamic_schema.deinit();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(@as(usize, 2), try writeTools(
        &out.writer,
        std.testing.allocator,
        .{
            .registry = .{ .tools = &registered },
            .advertised_names = &.{"read_file"},
            .advertised_functions = &.{registered[0].model_schema},
            .selected_dynamic = &.{.{
                .name = "mcp_search",
                .description = "Search.",
                .input_schema = dynamic_schema.value,
            }},
        },
    ));
    try std.testing.expect(std.mem.find(u8, out.written(), "\"name\":\"read_file\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"name\":\"mcp_search\"") != null);
}

test "Responses usage projection retains optional cached and reasoning detail" {
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "{\"usage\":{\"input_tokens\":17,\"output_tokens\":7,\"input_tokens_details\":{\"cached_tokens\":5,\"cache_write_tokens\":2},\"output_tokens_details\":{\"reasoning_tokens\":3}}}",
        .{},
    );
    defer parsed.deinit();
    const usage = parseUsage(parsed.value.object);
    try std.testing.expectEqual(@as(?u64, 17), usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 7), usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 5), usage.cache_read_tokens);
    try std.testing.expectEqual(@as(?u64, 2), usage.cache_write_tokens);
    try std.testing.expectEqual(@as(?u64, 3), usage.reasoning_tokens);
}

test "Responses protocol owns one subscription billing projection" {
    const alloc = std.testing.allocator;
    const billing = (try buildSubscriptionBilling(
        alloc,
        .codex,
        "gpt-test",
        42,
        .{
            .input_tokens = 17,
            .output_tokens = 7,
            .cache_read_tokens = 5,
            .cache_write_tokens = 2,
            .reasoning_tokens = 3,
        },
    )).?;
    defer alloc.free(@constCast(billing.model));
    try std.testing.expectEqualStrings("codex/gpt-test", billing.model);
    // A subscription carries no per-request price: the cost is unknown,
    // never zero, while token counts stay exact.
    try std.testing.expect(billing.total_cost == null);
    try std.testing.expectEqual(@as(u64, 17), billing.input_tokens);
    try std.testing.expectEqual(@as(u64, 7), billing.output_tokens);
    try std.testing.expectEqual(@as(u64, 5), billing.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 2), billing.cache_write_tokens);
    try std.testing.expectEqual(@as(?u64, 3), billing.reasoning_tokens);

    const bounded = (try buildSubscriptionBilling(
        alloc,
        .codex,
        "grok-test",
        43,
        .{
            .input_tokens = 10,
            .output_tokens = 4,
            .cache_read_tokens = 11,
            .cache_write_tokens = 12,
            .reasoning_tokens = 5,
        },
    )).?;
    defer alloc.free(@constCast(bounded.model));
    try std.testing.expectEqual(@as(u64, 0), bounded.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 0), bounded.cache_write_tokens);
    try std.testing.expectEqual(@as(?u64, null), bounded.reasoning_tokens);

    try std.testing.expect((try buildSubscriptionBilling(
        alloc,
        .codex,
        "gpt-test",
        44,
        .{ .input_tokens = 10 },
    )) == null);
}

const test_stream_limits = StreamLimits{
    .aggregate_bytes = 1_000_000,
    .events = 10_000,
    .tool_calls = 128,
    .tool_identity_bytes = 256,
    .tool_arguments_bytes = 65536,
    .provider_state_bytes = 65536,
};

fn testNoopStream(_: *anyopaque, _: []const u8, _: []const u8, _: ?i64) void {}

fn finishTestStream(
    alloc: std.mem.Allocator,
    events: []const []const u8,
    limits: StreamLimits,
    callbacks: StreamCallbacks,
) !types.ModelCompletion {
    var reducer = Reducer.init(alloc);
    defer reducer.deinit(alloc);
    var cancelled = std.atomic.Value(bool).init(false);
    for (events) |json| {
        _ = try reducer.applyJson(alloc, json, callbacks, &cancelled, null, limits);
    }
    return reducer.finish(alloc, &cancelled, limits);
}

fn finishTestStreamDefault(alloc: std.mem.Allocator, events: []const []const u8) !types.ModelCompletion {
    var noop: u8 = 0;
    const callbacks = StreamCallbacks{
        .context = &noop,
        .on_content = testNoopStream,
    };
    return finishTestStream(alloc, events, test_stream_limits, callbacks);
}

test "Responses stream replaces preview with conflicting function_call_arguments.done final" {
    const alloc = std.testing.allocator;
    const events = [_][]const u8{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"tool\"}}",
        "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{\\\"a\\\":1\"}",
        "{\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"{\\\"b\\\":2}\"}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}",
    };
    const completion = try finishTestStreamDefault(alloc, &events);
    defer types.freeToolCallSlice(alloc, @constCast(completion.tool_calls));
    try std.testing.expectEqualStrings("{\"b\":2}", completion.tool_calls[0].arguments_json);
}

test "Responses stream replaces preview with conflicting output_item.done final" {
    const alloc = std.testing.allocator;
    const events = [_][]const u8{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"tool\"}}",
        "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{\\\"a\\\":1\"}",
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"arguments\":\"{\\\"b\\\":2}\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}",
    };
    const completion = try finishTestStreamDefault(alloc, &events);
    defer types.freeToolCallSlice(alloc, @constCast(completion.tool_calls));
    try std.testing.expectEqualStrings("{\"b\":2}", completion.tool_calls[0].arguments_json);
}

test "Responses stream rejects two conflicting argument finals" {
    const alloc = std.testing.allocator;
    const events = [_][]const u8{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"tool\"}}",
        "{\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"{\\\"a\\\":1}\"}",
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"arguments\":\"{\\\"b\\\":2}\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}",
    };
    try std.testing.expectError(error.ConflictingToolArguments, finishTestStreamDefault(alloc, &events));
}

test "Responses stream accepts identical argument finals from done and output_item" {
    const alloc = std.testing.allocator;
    const events = [_][]const u8{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"tool\"}}",
        "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"four\"}",
        "{\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"four\"}",
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"arguments\":\"four\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}",
    };
    const completion = try finishTestStreamDefault(alloc, &events);
    defer types.freeToolCallSlice(alloc, @constCast(completion.tool_calls));
    try std.testing.expectEqualStrings("four", completion.tool_calls[0].arguments_json);
}

test "Responses stream accepts final equal to streamed preview without duplicating arguments" {
    const alloc = std.testing.allocator;
    const events = [_][]const u8{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"tool\"}}",
        "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{\\\"x\\\":1}\"}",
        "{\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"{\\\"x\\\":1}\"}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}",
    };
    const completion = try finishTestStreamDefault(alloc, &events);
    defer types.freeToolCallSlice(alloc, @constCast(completion.tool_calls));
    try std.testing.expectEqualStrings("{\"x\":1}", completion.tool_calls[0].arguments_json);
}

test "Responses stream accepts matching arguments.done after output_item.done final" {
    const alloc = std.testing.allocator;
    const events = [_][]const u8{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"tool\"}}",
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"arguments\":\"{\\\"a\\\":1}\"}}",
        "{\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"{\\\"a\\\":1}\"}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}",
    };
    const completion = try finishTestStreamDefault(alloc, &events);
    defer types.freeToolCallSlice(alloc, @constCast(completion.tool_calls));
    try std.testing.expectEqualStrings("{\"a\":1}", completion.tool_calls[0].arguments_json);
}

test "Responses stream rejects conflicting arguments.done after output_item.done final" {
    const alloc = std.testing.allocator;
    const events = [_][]const u8{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"tool\"}}",
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"arguments\":\"{\\\"a\\\":1}\"}}",
        "{\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"{\\\"b\\\":2}\"}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}",
    };
    try std.testing.expectError(error.ConflictingToolArguments, finishTestStreamDefault(alloc, &events));
}

test "Responses stream rejects oversized replacing output_item.done final" {
    const alloc = std.testing.allocator;
    const limits = StreamLimits{
        .aggregate_bytes = test_stream_limits.aggregate_bytes,
        .events = test_stream_limits.events,
        .tool_calls = test_stream_limits.tool_calls,
        .tool_identity_bytes = test_stream_limits.tool_identity_bytes,
        .tool_arguments_bytes = 3,
        .provider_state_bytes = test_stream_limits.provider_state_bytes,
    };
    const events = [_][]const u8{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"tool\"}}",
        "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"ab\"}",
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"arguments\":\"abcd\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}",
    };
    var noop: u8 = 0;
    const callbacks = StreamCallbacks{
        .context = &noop,
        .on_content = testNoopStream,
    };
    try std.testing.expectError(
        error.ToolArgumentsTooLarge,
        finishTestStream(alloc, &events, limits, callbacks),
    );
}

test "Responses stream emits tool input suffix for prefix-extending output_item.done final only" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        tool_input: std.ArrayList(u8) = .empty,

        fn onContent(_: *anyopaque, _: []const u8, _: []const u8, _: ?i64) void {}
        fn onToolInput(raw: *anyopaque, _: []const u8, chunk: []const u8, _: ?i64) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.tool_input.appendSlice(alloc, chunk) catch unreachable;
        }
    };
    var capture: Capture = .{};
    defer capture.tool_input.deinit(alloc);

    const prefix_events = [_][]const u8{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"tool\"}}",
        "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{\\\"a\\\":1\"}",
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"arguments\":\"{\\\"a\\\":1}\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}",
    };
    const callbacks = StreamCallbacks{
        .context = &capture,
        .on_content = Capture.onContent,
        .on_tool_input = Capture.onToolInput,
    };
    const prefix_completion = try finishTestStream(alloc, &prefix_events, test_stream_limits, callbacks);
    defer types.freeToolCallSlice(alloc, @constCast(prefix_completion.tool_calls));
    try std.testing.expectEqualStrings("{\"a\":1}", prefix_completion.tool_calls[0].arguments_json);
    try std.testing.expectEqualStrings("{\"a\":1}", capture.tool_input.items);

    capture.tool_input.clearRetainingCapacity();
    const replace_events = [_][]const u8{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"tool\"}}",
        "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{\\\"a\\\":1\"}",
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"arguments\":\"{\\\"b\\\":2}\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}",
    };
    const replace_completion = try finishTestStream(alloc, &replace_events, test_stream_limits, callbacks);
    defer types.freeToolCallSlice(alloc, @constCast(replace_completion.tool_calls));
    try std.testing.expectEqualStrings("{\"b\":2}", replace_completion.tool_calls[0].arguments_json);
    try std.testing.expectEqualStrings("{\"a\":1", capture.tool_input.items);
}

test "Responses input emits provider ids while linking results by item id" {
    const alloc = std.testing.allocator;
    var calls = [_]types.ToolCall{.{
        .id = "item_abc",
        .name = "read_file",
        .arguments_json = "{\"path\":\"a.txt\"}",
        .provider_id = "call_provider",
    }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "contents", .tool_call_id = "item_abc", .tool_name = "read_file" },
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeInput(&out.writer, alloc, &messages, null, .{
        .tool_calls = 128,
        .tool_identity_bytes = 256,
        .tool_arguments_bytes = 65536,
        .provider_state_bytes = 65536,
    });
    const body = out.written();
    try std.testing.expect(std.mem.find(u8, body, "\"call_id\":\"call_provider\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "item_abc") == null);
}

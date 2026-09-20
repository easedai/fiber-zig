const std = @import("std");
const chatgpt_oauth = @import("../core/auth/chatgpt_oauth.zig");
const connection_mod = @import("../protocols/presets/connection.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const secret = @import("../core/auth/secret.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const types = @import("../core/shared/types.zig");
const gateway_client = @import("client.zig");
const responses_protocol = @import("responses_protocol.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");

const Allocator = std.mem.Allocator;
const endpoint = "https://chatgpt.com/backend-api/codex/responses";
const codex_connection_name = "codex";
const e2e_endpoint_env = "FIBER_E2E_OPENAI_CODEX_RESPONSES_URL";
const max_error_body_bytes: usize = 1024 * 1024;
const max_sse_line_bytes: usize = 32 * 1024 * 1024;
const max_sse_aggregate_bytes: usize = 64 * 1024 * 1024;
const max_sse_events: usize = 100_000;
const max_tool_calls: usize = 128;
const max_tool_identity_bytes: usize = 1024;
const max_tool_arguments_bytes: usize = 4 * 1024 * 1024;
const max_provider_state_bytes: usize = 4 * 1024 * 1024;
const transfer_buffer_bytes: usize = 256 * 1024;
const connect_timeout_ms: i64 = 30_000;
/// Mid-stream stall patience on the Codex SSE path. Silence after headers is
/// measured between events, not as total stream duration.
const codex_stream_stall_timeout_ms: i64 = 600_000;
/// Caps the refresh chain: 256 KiB of newline-free junk every (idle window - 1)
/// would otherwise keep the stall watch alive for ~21 hours before the 32 MiB
/// line cap fires. A single slow >256 KiB SSE line is comfortably inside this.
const codex_stream_total_budget_ms: i64 = 30 * 60 * 1000;

const CodexStallCause = enum {
    idle,
    budget,

    fn detail(self: CodexStallCause) []const u8 {
        return switch (self) {
            .idle => "codex stream stalled",
            .budget => "codex stream exceeded the 30 minute response budget",
        };
    }
};

const CodexLimits = struct {
    aggregate_bytes: usize = max_sse_aggregate_bytes,
    events: usize = max_sse_events,
    tool_calls: usize = max_tool_calls,
    tool_identity_bytes: usize = max_tool_identity_bytes,
    tool_arguments_bytes: usize = max_tool_arguments_bytes,
    provider_state_bytes: usize = max_provider_state_bytes,
    stall_timeout_ms: i64 = codex_stream_stall_timeout_ms,
    total_budget_ms: i64 = codex_stream_total_budget_ms,
    stall_watch: ?*gateway_client.StreamStallWatch = null,
    stall_cause: ?*CodexStallCause = null,
};

pub const agent_stream_provider = stream_provider.Provider{
    .stream_fn = streamCompletion,
};

fn validateModel(model: []const u8) !void {
    if (model.len == 0 or model.len > 1024) return error.InvalidOpenAICodexModel;
    for (model) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return error.InvalidOpenAICodexModel;
    }
}

pub fn buildRequest(
    alloc: Allocator,
    request: stream_provider.RequestData,
) ![]u8 {
    try validateModel(request.model);
    if (request.budget) |budget| {
        if (budget.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
        _ = budget.deadline;
    }

    var instructions: std.Io.Writer.Allocating = .init(alloc);
    defer instructions.deinit();
    for (request.messages) |message| {
        if (message.role != .system) continue;
        const text = message.content orelse continue;
        if (text.len == 0) continue;
        if (instructions.written().len > 0) try instructions.writer.writeAll("\n\n");
        try instructions.writer.writeAll(text);
    }
    if (instructions.written().len == 0) try instructions.writer.writeAll("You are a helpful assistant.");

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"model\":");
    try std.json.Stringify.value(request.model, .{}, writer);
    try writer.writeAll(",\"store\":false,\"stream\":true,\"instructions\":");
    try std.json.Stringify.value(instructions.written(), .{}, writer);
    try writer.writeAll(",\"input\":[");
    try writeResponsesInput(writer, alloc, request.messages, request.verified_images);
    try writer.writeByte(']');

    _ = try responses_protocol.writeTools(writer, alloc, request.tools);
    try writer.writeAll(",\"tool_choice\":");
    try std.json.Stringify.value(request.tool_choice.label(), .{}, writer);
    try writer.writeAll(",\"parallel_tool_calls\":true,\"include\":[\"reasoning.encrypted_content\"]");
    // Codex exposes Fast mode as its priority service tier for supported
    // ChatGPT subscription models.
    if (request.provider_options.fast) try writer.writeAll(",\"service_tier\":\"priority\"");

    try writer.writeAll(",\"text\":{\"verbosity\":\"low\"");
    if (request.response_format) |format| {
        if (format.schema != .object) return error.InvalidStructuredResponseSchema;
        try writer.writeAll(",\"format\":{\"type\":\"json_schema\",\"name\":");
        try std.json.Stringify.value(format.name, .{}, writer);
        try writer.writeAll(",\"description\":");
        try std.json.Stringify.value(format.description, .{}, writer);
        try writer.writeAll(",\"schema\":");
        try std.json.Stringify.value(format.schema, .{}, writer);
        try writer.writeAll(",\"strict\":true}");
    }
    try writer.writeByte('}');

    if (request.provider_options.reasoning) |effort| {
        const label = if (std.mem.eql(u8, effort.label(), "minimal")) "low" else effort.label();
        try writer.writeAll(",\"reasoning\":{\"effort\":");
        try std.json.Stringify.value(label, .{}, writer);
        try writer.writeAll(",\"summary\":\"auto\"}");
    }
    // The ChatGPT Codex endpoint chooses the model's output limit and rejects
    // the public Responses API max_output_tokens parameter.
    try writer.writeByte('}');
    return out.toOwnedSlice();
}

fn writeResponsesInput(
    writer: *std.Io.Writer,
    alloc: Allocator,
    messages: []const types.ChatMessage,
    images: ?[]const image_attachments.VerifiedSnapshot,
) !void {
    return responses_protocol.writeInput(writer, alloc, messages, images, .{
        .tool_calls = max_tool_calls,
        .tool_identity_bytes = max_tool_identity_bytes,
        .tool_arguments_bytes = max_tool_arguments_bytes,
        .provider_state_bytes = max_provider_state_bytes,
    }) catch |err| switch (err) {
        error.ProviderStateTooLarge => error.OpenAICodexProviderStateTooLarge,
        error.InvalidProviderState => error.InvalidOpenAICodexProviderState,
        error.ToolCallLimitExceeded => error.OpenAICodexToolCallLimitExceeded,
        error.ToolArgumentsTooLarge => error.OpenAICodexToolArgumentsTooLarge,
        else => err,
    };
}

fn streamCompletion(
    _: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.ModelRequest,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    if (request.credential.source != .chatgpt_subscription) {
        return stream_provider.failResult(error.CodexSubscriptionCredentialRequired);
    }
    try validateModel(request.model);
    const payload = try buildRequest(alloc, request.data());
    defer alloc.free(payload);
    return streamPrepared(alloc, request, payload) catch |err| {
        if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
        request.attempt_evidence.network_failure = gateway_client.networkFailureEvidence(err, request.delivery.load());
        return err;
    };
}

const OpenedRequest = struct {
    request: ?std.http.Client.Request,

    pub fn deinit(self: *OpenedRequest, _: Allocator) void {
        if (self.request) |*request| request.deinit();
        self.request = null;
    }

    pub fn take(self: *OpenedRequest) std.http.Client.Request {
        const request = self.request.?;
        self.request = null;
        return request;
    }
};

const OpenRequestOperation = struct {
    client: *std.http.Client,
    uri: std.Uri,
    auth_header: []const u8,
    extra_headers: []const std.http.Header,

    pub fn run(self: *@This()) !OpenedRequest {
        return .{ .request = try self.client.request(.POST, self.uri, .{
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = .{ .override = self.auth_header },
                .accept_encoding = .omit,
                .user_agent = .{ .override = gateway_client.user_agent },
            },
            .extra_headers = self.extra_headers,
            .keep_alive = false,
            .redirect_behavior = .unhandled,
        }) };
    }
};

/// Refusal for an insecure endpoint, naming the actual connection via the
/// shared helper — never a hardcoded vendor. Built separately so tests pin
/// the message without touching the network.
fn insecure_transport_refusal(alloc: Allocator, send: connection_mod.CredentialSend) !stream_provider.Result {
    const detail = try connection_mod.insecure_transport_detail(alloc, send);
    return .{ .failed = .{
        .kind = .invalid_request,
        .detail = detail,
        .ownership = .owned,
    } };
}

pub fn streamPrepared(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    payload: []const u8,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    const override = io_mod.getenv(e2e_endpoint_env);
    if (override) |candidate| {
        _ = std.Uri.parse(candidate) catch return stream_provider.failResult(error.InvalidE2EOpenAICodexEndpoint);
    }
    const request_endpoint = override orelse endpoint;
    const account_id = try chatgpt_oauth.extractAccountId(alloc, request.credential.secret);
    defer alloc.free(account_id);
    const uri = try std.Uri.parse(request_endpoint);

    var extra_headers_buf: [7]std.http.Header = undefined;
    var extra_count: usize = 0;
    extra_headers_buf[extra_count] = .{ .name = "chatgpt-account-id", .value = account_id };
    extra_count += 1;
    extra_headers_buf[extra_count] = .{ .name = "originator", .value = "fiber" };
    extra_count += 1;
    extra_headers_buf[extra_count] = .{ .name = "OpenAI-Beta", .value = "responses=experimental" };
    extra_count += 1;
    extra_headers_buf[extra_count] = .{ .name = "accept", .value = "text/event-stream" };
    extra_count += 1;
    if (request.session_id) |session_id| if (session_id.len > 0) {
        extra_headers_buf[extra_count] = .{ .name = "session-id", .value = session_id };
        extra_count += 1;
        extra_headers_buf[extra_count] = .{ .name = "x-client-request-id", .value = session_id };
        extra_count += 1;
    };

    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    const connect_deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(connect_timeout_ms),
    });
    try request.admission.admit();
    // The credential send runs through the shared choke after admission on
    // purpose: a `.failed` value returned before admission is masked
    // upstream as ProviderAdmissionMissing, while admission itself is
    // memory-only, so this refusal still precedes all network I/O with the
    // connection named. The send carries the connection identity and the
    // resolved endpoint — the override when set, else the compiled
    // `https://` default — and the choke mints the only `Authorization`
    // value this transport may attach, so this send site cannot bypass the
    // guard: `OpenRequestOperation` below is fed only from here. The
    // catalog fetch (openai_codex_models.zig) keeps its own loopback-only
    // override check until it mints through the choke (#405). A keyed
    // credential never crosses plain HTTP off loopback (decision 12).
    const send = connection_mod.CredentialSend{
        .connection_name = codex_connection_name,
        .kind = .oauth,
        .base_url = request_endpoint,
    };
    const maybe_auth_header = connection_mod.checked_authorization(
        alloc,
        send,
        request.credential.secret,
    ) catch |err| switch (err) {
        error.InsecureCredentialTransport => return insecure_transport_refusal(alloc, send),
        // Unreachable on this path: the override pre-parse above rejects
        // unparseable URLs, and the lease always carries a secret.
        error.InvalidBaseUrl, error.MissingCredential => return stream_provider.failResult(error.InvalidE2EOpenAICodexEndpoint),
        error.OutOfMemory => return err,
    };
    const auth_header = maybe_auth_header orelse
        return stream_provider.failResult(error.CodexSubscriptionCredentialRequired);
    defer secret.zeroAndFree(alloc, auth_header);
    var open_operation = OpenRequestOperation{
        .client = &client,
        .uri = uri,
        .auth_header = auth_header,
        .extra_headers = extra_headers_buf[0..extra_count],
    };
    var opened = try gateway_client.runBoundedHttpOperation(
        OpenedRequest,
        alloc,
        request.cancel_flag,
        connect_deadline,
        &open_operation,
    );
    var http_request = opened.take();
    defer http_request.deinit();
    var stall_watch: gateway_client.StreamStallWatch = .{};
    var cancel_watch_done = std.atomic.Value(bool).init(false);
    const cancel_watcher = if (http_request.connection) |connection|
        try gateway_client.spawnHttpCancelWatcher(
            &cancel_watch_done,
            request.cancel_flag,
            connection.stream_writer.stream,
            &stall_watch,
        )
    else
        null;
    defer {
        cancel_watch_done.store(true, .seq_cst);
        if (cancel_watcher) |thread| thread.join();
    }
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    http_request.transfer_encoding = .{ .content_length = payload.len };
    var send_buffer: [8192]u8 = undefined;
    request.delivery.markPossiblySent();
    var body_writer = try http_request.sendBodyUnflushed(&send_buffer);
    try body_writer.writer.writeAll(payload);
    try body_writer.end();
    if (http_request.connection) |connection| try connection.flush();
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    var response = try http_request.receiveHead(&.{});
    if (response.head.status != .ok) {
        var transfer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer);
        const body = reader.allocRemaining(alloc, .limited(max_error_body_bytes)) catch |err| switch (err) {
            error.StreamTooLong => try alloc.dupe(u8, "OpenAI Codex error response exceeded the local limit"),
            else => return err,
        };
        return .{ .failed = .{
            .kind = failureKind(response.head.status),
            .detail = body,
            .ownership = .owned,
        } };
    }

    var transfer_buffer: [transfer_buffer_bytes]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    var events = request.events;
    var stall_cause: CodexStallCause = .idle;
    var completion = consumeSse(
        alloc,
        reader,
        &events,
        EventBridge.content,
        EventBridge.toolStart,
        EventBridge.reasoning,
        EventBridge.toolInput,
        request.cancel_flag,
        request.content_capture_limit,
        .{
            .stall_timeout_ms = codex_stream_stall_timeout_ms,
            .stall_watch = &stall_watch,
            .stall_cause = &stall_cause,
        },
    ) catch |err| switch (err) {
        error.OpenAICodexStreamStalled => return .{ .failed = .{
            .kind = .stream_stalled,
            .detail = try alloc.dupe(u8, stall_cause.detail()),
            .ownership = .owned,
        } },
        else => return err,
    };
    errdefer {
        var owned = stream_provider.Result{ .completed = .{
            .completion = completion,
            .ownership = .owned,
        } };
        owned.deinit(alloc);
    }
    const usage_outcome: stream_provider.UsageOutcome = usage: {
        if (completion.generation_id == null) {
            break :usage .{ .unavailable = .possibly_billed };
        }
        completion.billing = try responses_protocol.buildSubscriptionBilling(
            alloc,
            .codex,
            request.model,
            @max(io_mod.milliTimestamp(), 0),
            completion.usage,
        ) orelse break :usage .{ .unavailable = .possibly_billed };
        break :usage .{ .exact = .codex };
    };
    return .{ .completed = .{
        .completion = completion,
        .usage = usage_outcome,
        .ownership = .owned,
    } };
}

const EventBridge = struct {
    fn sink(raw: *anyopaque) *stream_provider.EventSink {
        return @ptrCast(@alignCast(raw));
    }

    fn content(raw: *anyopaque, item_id: []const u8, chunk: []const u8, output_index: ?i64) void {
        sink(raw).emit(.{ .content_delta = .{ .item_id = item_id, .chunk = chunk, .output_index = output_index } });
    }

    fn reasoning(raw: *anyopaque, item_id: []const u8, chunk: []const u8, output_index: ?i64) void {
        sink(raw).emit(.{ .reasoning_delta = .{ .item_id = item_id, .chunk = chunk, .output_index = output_index } });
    }

    fn toolInput(raw: *anyopaque, _: []const u8, chunk: []const u8, _: ?i64) void {
        sink(raw).emit(.{ .tool_input_delta = chunk });
    }

    fn toolStart(raw: *anyopaque, id: []const u8, name: []const u8, label: ?[]const u8) void {
        sink(raw).emit(.{ .tool_started = .{ .id = id, .name = name, .label = label } });
    }
};

fn failureKind(status: std.http.Status) stream_provider.FailureKind {
    return switch (status) {
        .bad_request => .invalid_request,
        .unauthorized => .unauthorized,
        .forbidden => .forbidden,
        .payload_too_large => .request_too_large,
        .too_many_requests => .rate_limited,
        .internal_server_error => .server_error,
        .bad_gateway => .bad_gateway,
        .service_unavailable => .unavailable,
        .gateway_timeout => .gateway_timeout,
        else => .provider_error,
    };
}

const SseReader = struct {
    pending_line: std.ArrayList(u8) = .empty,

    fn deinit(self: *SseReader, alloc: Allocator) void {
        self.pending_line.deinit(alloc);
    }

    fn release(self: *SseReader) void {
        self.pending_line.clearRetainingCapacity();
    }

    fn next(self: *SseReader, alloc: Allocator, reader: anytype, stall: *CodexStreamStall) !?[]const u8 {
        while (true) {
            const line = try self.readLine(alloc, reader, stall) orelse return null;
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0 or trimmed[0] == ':') {
                self.release();
                continue;
            }
            if (!std.mem.startsWith(u8, trimmed, "data:")) {
                self.release();
                continue;
            }
            const data = std.mem.trim(u8, trimmed["data:".len..], " \t");
            if (std.mem.eql(u8, data, "[DONE]")) return null;
            return data;
        }
    }

    fn readLine(self: *SseReader, alloc: Allocator, reader: anytype, stall: *CodexStreamStall) !?[]const u8 {
        while (true) {
            const fragment = reader.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    const buffered = reader.buffered();
                    if (buffered.len == 0) return error.OpenAICodexSseReadStalled;
                    if (buffered.len > max_sse_line_bytes - self.pending_line.items.len) {
                        return error.OpenAICodexSseEventTooLarge;
                    }
                    try stall.markOrExpire();
                    try self.pending_line.appendSlice(alloc, buffered);
                    reader.tossBuffered();
                    continue;
                },
                error.ReadFailed => return error.ReadFailed,
            } orelse {
                if (self.pending_line.items.len > 0) {
                    try stall.markOrExpire();
                    return self.pending_line.items;
                }
                return null;
            };
            try stall.markOrExpire();
            if (fragment.len > max_sse_line_bytes - self.pending_line.items.len) {
                return error.OpenAICodexSseEventTooLarge;
            }
            if (self.pending_line.items.len == 0) return fragment;
            try self.pending_line.appendSlice(alloc, fragment);
            return self.pending_line.items;
        }
    }
};

const CodexStreamStall = struct {
    last_progress_ms: i64,
    started_ms: i64,
    timeout_ms: i64,
    total_budget_ms: i64,
    watch: ?*gateway_client.StreamStallWatch,
    cause_out: ?*CodexStallCause = null,

    fn init(
        timeout_ms: i64,
        total_budget_ms: i64,
        watch: ?*gateway_client.StreamStallWatch,
        cause_out: ?*CodexStallCause,
    ) CodexStreamStall {
        if (watch) |armed| armed.arm(timeout_ms);
        var stall: CodexStreamStall = .{
            .last_progress_ms = 0,
            .started_ms = gateway_client.stallClockMillis(),
            .timeout_ms = timeout_ms,
            .total_budget_ms = total_budget_ms,
            .watch = watch,
            .cause_out = cause_out,
        };
        stall.mark();
        return stall;
    }

    fn mark(self: *CodexStreamStall) void {
        self.last_progress_ms = gateway_client.stallClockMillis();
        if (self.watch) |watch| watch.markProgress();
    }

    fn markOrExpire(self: *CodexStreamStall) !void {
        self.mark();
        try self.failIfExpired();
    }

    fn failIfExpired(self: *const CodexStreamStall) !void {
        const expiry = self.cause() orelse return;
        if (self.cause_out) |slot| slot.* = expiry;
        return error.OpenAICodexStreamStalled;
    }

    fn expired(self: *const CodexStreamStall) bool {
        return self.cause() != null;
    }

    fn cause(self: *const CodexStreamStall) ?CodexStallCause {
        const now = gateway_client.stallClockMillis();
        if (self.total_budget_ms > 0 and now - self.started_ms >= self.total_budget_ms) return .budget;
        if (self.watch) |watch| {
            if (watch.expired()) return .idle;
            return null;
        }
        if (now - self.last_progress_ms >= self.timeout_ms) return .idle;
        return null;
    }
};

fn consumeSse(
    alloc: Allocator,
    reader: anytype,
    callback_ctx: *anyopaque,
    on_content_chunk: stream_provider.StreamCallback,
    on_tool_start: ?stream_provider.ToolStartCallback,
    on_reasoning_chunk: ?stream_provider.StreamCallback,
    on_tool_input_chunk: ?stream_provider.StreamCallback,
    cancel_flag: *std.atomic.Value(bool),
    content_capture_limit: ?usize,
    limits: CodexLimits,
) !types.ModelCompletion {
    var reducer = responses_protocol.Reducer.init(alloc);
    defer reducer.deinit(alloc);
    var sse: SseReader = .{};
    defer sse.deinit(alloc);
    const callbacks = responses_protocol.StreamCallbacks{
        .context = callback_ctx,
        .on_content = on_content_chunk,
        .on_tool_start = on_tool_start,
        .on_reasoning = on_reasoning_chunk,
        .on_tool_input = on_tool_input_chunk,
    };
    const stream_limits = responses_protocol.StreamLimits{
        .aggregate_bytes = limits.aggregate_bytes,
        .events = limits.events,
        .tool_calls = limits.tool_calls,
        .tool_identity_bytes = limits.tool_identity_bytes,
        .tool_arguments_bytes = limits.tool_arguments_bytes,
        .provider_state_bytes = limits.provider_state_bytes,
    };
    var stall = CodexStreamStall.init(
        limits.stall_timeout_ms,
        limits.total_budget_ms,
        limits.stall_watch,
        limits.stall_cause,
    );
    while (true) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        try stall.failIfExpired();
        const json_text = sse.next(alloc, reader, &stall) catch |err| switch (err) {
            error.ReadFailed => {
                try stall.failIfExpired();
                return error.ReadFailed;
            },
            else => return err,
        } orelse {
            try stall.failIfExpired();
            break;
        };
        defer sse.release();
        if (reducer.applyJson(
            alloc,
            json_text,
            callbacks,
            cancel_flag,
            content_capture_limit,
            stream_limits,
        ) catch |err| return mapReducerError(err)) break;
    }
    return reducer.finish(alloc, cancel_flag, stream_limits) catch |err|
        return mapReducerError(err);
}

fn mapReducerError(err: anyerror) anyerror {
    return switch (err) {
        error.InvalidEvent => error.InvalidOpenAICodexSseEvent,
        error.ResponseFailed => error.OpenAICodexResponseFailed,
        error.StreamIncomplete => error.OpenAICodexStreamIncomplete,
        error.ToolCallLimitExceeded => error.OpenAICodexToolCallLimitExceeded,
        error.ToolArgumentsTooLarge => error.OpenAICodexToolArgumentsTooLarge,
        error.ConflictingToolArguments => error.OpenAICodexConflictingToolArguments,
        error.ResourceLimitExceeded => error.OpenAICodexResourceLimitExceeded,
        else => err,
    };
}

test "OpenAI Codex request uses Responses input and converts AI SDK tool schemas" {
    const read_file_schema = model_tool_schema.FunctionSchema{
        .name = "read_file",
        .description = "Read",
        .input_schema = .{},
    };
    const messages = [_]types.ChatMessage{
        .{ .role = .system, .content = "Be concise." },
        .{ .role = .user, .content = "Read it." },
        .{
            .role = .assistant,
            .tool_calls = &.{.{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"README.md\"}" }},
            .provider_state_json = "[{\"id\":\"rs_1\",\"type\":\"reasoning\",\"encrypted_content\":\"opaque\"}]",
        },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "contents" },
    };
    const body = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.4",
        .messages = &messages,
        .tools = .{ .additional_functions = &.{read_file_schema} },
        .tool_choice = .auto,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high"), .fast = true },
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"gpt-5.4\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"instructions\":\"Be concise.\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"type\":\"function_call_output\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"encrypted_content\":\"opaque\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"parameters\":{\"type\":\"object\",\"properties\":{}}") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"reasoning\":{\"effort\":\"high\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"service_tier\":\"priority\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"max_output_tokens\"") == null);
}

fn makeSizedProviderState(alloc: Allocator, size: usize) ![]u8 {
    const prefix = "[{\"type\":\"reasoning\",\"encrypted_content\":\"";
    const suffix = "\"}]";
    if (size < prefix.len + suffix.len) return error.TestProviderStateSizeTooSmall;
    const state = try alloc.alloc(u8, size);
    @memcpy(state[0..prefix.len], prefix);
    @memset(state[prefix.len .. size - suffix.len], 'x');
    @memcpy(state[size - suffix.len ..], suffix);
    return state;
}

fn makeSizedToolArguments(alloc: Allocator, size: usize) ![]u8 {
    const prefix = "{\"value\":\"";
    const suffix = "\"}";
    if (size < prefix.len + suffix.len) return error.TestToolArgumentsSizeTooSmall;
    const arguments = try alloc.alloc(u8, size);
    @memcpy(arguments[0..prefix.len], prefix);
    @memset(arguments[prefix.len .. size - suffix.len], 'x');
    @memcpy(arguments[size - suffix.len ..], suffix);
    return arguments;
}

fn buildOpenAICodexReplay(messages: []const types.ChatMessage) ![]u8 {
    return buildRequest(std.testing.allocator, .{
        .model = "gpt-5.6-sol",
        .messages = messages,
        .tool_choice = .none,
        .provider_options = .{},
    });
}

fn expectOpenAICodexReplaySuccess(messages: []const types.ChatMessage) !void {
    const body = try buildOpenAICodexReplay(messages);
    std.testing.allocator.free(body);
}

fn expectOpenAICodexReplayError(expected: anyerror, messages: []const types.ChatMessage) !void {
    const result = buildOpenAICodexReplay(messages);
    if (result) |body| {
        std.testing.allocator.free(body);
        return error.TestExpectedOpenAICodexReplayError;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
}

test "OpenAI Codex replay provider state accepts the limit and rejects one byte beyond" {
    {
        const provider_state = try makeSizedProviderState(std.testing.allocator, max_provider_state_bytes);
        defer std.testing.allocator.free(provider_state);
        const messages = [_]types.ChatMessage{.{
            .role = .assistant,
            .provider_state_json = provider_state,
        }};
        try expectOpenAICodexReplaySuccess(&messages);
    }
    {
        const provider_state = try makeSizedProviderState(std.testing.allocator, max_provider_state_bytes + 1);
        defer std.testing.allocator.free(provider_state);
        const messages = [_]types.ChatMessage{.{
            .role = .assistant,
            .provider_state_json = provider_state,
        }};
        try expectOpenAICodexReplayError(error.OpenAICodexProviderStateTooLarge, &messages);
    }
}

test "OpenAI Codex replay tool count accepts the limit and rejects one call beyond" {
    var calls: [max_tool_calls + 1]types.ToolCall = undefined;
    for (&calls) |*call| call.* = .{ .id = "call", .name = "read_file", .arguments_json = "{}" };
    var message: types.ChatMessage = .{ .role = .assistant, .tool_calls = calls[0..max_tool_calls] };
    try expectOpenAICodexReplaySuccess(&.{message});
    message.tool_calls = &calls;
    try expectOpenAICodexReplayError(error.OpenAICodexToolCallLimitExceeded, &.{message});
}

test "OpenAI Codex replay tool identities accept the limit and reject one byte beyond" {
    const identity = try std.testing.allocator.alloc(u8, max_tool_identity_bytes + 1);
    defer std.testing.allocator.free(identity);
    @memset(identity, 'i');
    var call: types.ToolCall = .{ .id = identity[0..max_tool_identity_bytes], .name = "read", .arguments_json = "{}" };
    var message: types.ChatMessage = .{ .role = .assistant, .tool_calls = &.{call} };
    try expectOpenAICodexReplaySuccess(&.{message});
    call.id = identity;
    message.tool_calls = &.{call};
    try expectOpenAICodexReplayError(error.OpenAICodexToolCallLimitExceeded, &.{message});

    call = .{ .id = "call", .name = identity[0..max_tool_identity_bytes], .arguments_json = "{}" };
    message.tool_calls = &.{call};
    try expectOpenAICodexReplaySuccess(&.{message});
    call.name = identity;
    message.tool_calls = &.{call};
    try expectOpenAICodexReplayError(error.OpenAICodexToolCallLimitExceeded, &.{message});
}

test "OpenAI Codex replay tool arguments accept the limit and reject one byte beyond" {
    {
        const arguments = try makeSizedToolArguments(std.testing.allocator, max_tool_arguments_bytes);
        defer std.testing.allocator.free(arguments);
        const calls = [_]types.ToolCall{.{ .id = "call", .name = "read", .arguments_json = arguments }};
        const messages = [_]types.ChatMessage{.{ .role = .assistant, .tool_calls = &calls }};
        try expectOpenAICodexReplaySuccess(&messages);
    }
    {
        const arguments = try makeSizedToolArguments(std.testing.allocator, max_tool_arguments_bytes + 1);
        defer std.testing.allocator.free(arguments);
        const calls = [_]types.ToolCall{.{ .id = "call", .name = "read", .arguments_json = arguments }};
        const messages = [_]types.ChatMessage{.{ .role = .assistant, .tool_calls = &calls }};
        try expectOpenAICodexReplayError(error.OpenAICodexToolArgumentsTooLarge, &messages);
    }
}

test "OpenAI Codex standard requests omit the priority service tier" {
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.6-sol",
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"service_tier\"") == null);
}

test "OpenAI Codex serializes each verified image directly once" {
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Describe it." }};
    const images = [_]image_attachments.VerifiedSnapshot{.{
        .bytes = @constCast(&[_]u8{ 1, 2, 3, 4 }),
        .media_type = "image/png",
    }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.6-sol",
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
        .verified_images = &images,
    });
    defer std.testing.allocator.free(body);

    const marker = "\"type\":\"input_image\"";
    const first = std.mem.find(u8, body, marker) orelse return error.TestExpectedImage;
    try std.testing.expect(std.mem.findPos(u8, body, first + marker.len, marker) == null);
    try std.testing.expect(std.mem.find(u8, body, "data:image/png;base64,AQIDBA==") != null);
}

fn writeHistorySnapshotFile(tmp: *std.testing.TmpDir, name: []const u8, bytes: []const u8) !void {
    var file = try tmp.dir.createFile(std.testing.io, name, .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, bytes);
}

fn historySnapshotDigestHex(bytes: []const u8) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(bytes);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn makeHistoryImageAttachment(
    alloc: Allocator,
    id: usize,
    snapshot_path: []const u8,
    digest_hex: []const u8,
) !types.ImageAttachment {
    return .{
        .id = id,
        .path = try alloc.dupe(u8, "/tmp/source.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
        .snapshot_path = try alloc.dupe(u8, snapshot_path),
        .snapshot_sha256 = try alloc.dupe(u8, digest_hex),
    };
}

fn buildHistoryReplayBody(alloc: Allocator, messages: []const types.ChatMessage) ![]u8 {
    return buildRequest(alloc, .{
        .model = "gpt-5.6-sol",
        .messages = messages,
        .tool_choice = .none,
        .provider_options = .{},
    });
}

/// Extracts the in-place image_unavailable notice from a request body and
/// asserts its exact payload. A malformed notice (e.g. a stray quote)
/// fails here: the inner text will not parse or fields will mismatch.
fn expectImageUnavailableNotice(
    body: []const u8,
    image_id: usize,
    reason: []const u8,
    detail: []const u8,
) !void {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("input") orelse return error.TestExpectedInput;
    var found = false;
    for (input.array.items) |item| {
        if (item != .object) continue;
        const content = item.object.get("content") orelse continue;
        if (content != .array) continue;
        for (content.array.items) |part| {
            if (part != .object) continue;
            const part_type = part.object.get("type") orelse continue;
            if (part_type != .string or !std.mem.eql(u8, part_type.string, "input_text")) continue;
            const text = part.object.get("text") orelse continue;
            if (text != .string or std.mem.find(u8, text.string, "image_unavailable") == null) continue;
            var notice = try std.json.parseFromSlice(std.json.Value, alloc, text.string, .{});
            defer notice.deinit();
            try std.testing.expectEqual(@as(usize, 4), notice.value.object.count());
            const notice_type = notice.value.object.get("type") orelse return error.TestExpectedNoticeType;
            try std.testing.expectEqualStrings("image_unavailable", notice_type.string);
            const notice_id = notice.value.object.get("image_id") orelse return error.TestExpectedNoticeId;
            try std.testing.expectEqual(image_id, @as(usize, @intCast(notice_id.integer)));
            const notice_reason = notice.value.object.get("reason") orelse return error.TestExpectedNoticeReason;
            try std.testing.expectEqualStrings(reason, notice_reason.string);
            const notice_detail = notice.value.object.get("detail") orelse return error.TestExpectedNoticeDetail;
            try std.testing.expectEqualStrings(detail, notice_detail.string);
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "OpenAI Codex resumed history notices a missing snapshot without failing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_root);
    const missing_path = try std.fs.path.join(alloc, &.{ tmp_root, "gone.bin" });
    defer alloc.free(missing_path);

    const attachment = try makeHistoryImageAttachment(
        alloc,
        7,
        missing_path,
        "a" ** 64,
    );
    defer types.freeImageAttachment(alloc, attachment);
    const images = [_]types.ImageAttachment{attachment};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "Fix it [Image #7]", .images = &images },
        .{ .role = .user, .content = "Continue." },
    };
    const body = try buildHistoryReplayBody(alloc, &messages);
    defer alloc.free(body);

    try expectImageUnavailableNotice(body, 7, "missing", "FileNotFound");
    try std.testing.expect(std.mem.find(u8, body, "input_image") == null);
}

test "OpenAI Codex resumed history notices a corrupt snapshot without failing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const png_bytes = "\x89PNG\r\n\x1a\nvalid-image-bytes";
    try writeHistorySnapshotFile(&tmp, "image-7.bin", "tampered-bytes");
    const snapshot_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "image-7.bin");
    defer alloc.free(snapshot_path);
    const digest_hex = historySnapshotDigestHex(png_bytes);

    const attachment = try makeHistoryImageAttachment(alloc, 7, snapshot_path, &digest_hex);
    defer types.freeImageAttachment(alloc, attachment);
    const images = [_]types.ImageAttachment{attachment};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "Fix it [Image #7]", .images = &images },
        .{ .role = .user, .content = "Continue." },
    };
    const body = try buildHistoryReplayBody(alloc, &messages);
    defer alloc.free(body);

    try expectImageUnavailableNotice(body, 7, "corrupt", "ImageSnapshotCorrupt");
    try std.testing.expect(std.mem.find(u8, body, "input_image") == null);
}

test "OpenAI Codex resumed history rehydrates a valid snapshot unchanged" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const png_bytes = "\x89PNG\r\n\x1a\nvalid-image-bytes";
    try writeHistorySnapshotFile(&tmp, "image-7.bin", png_bytes);
    const snapshot_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "image-7.bin");
    defer alloc.free(snapshot_path);
    const digest_hex = historySnapshotDigestHex(png_bytes);

    const attachment = try makeHistoryImageAttachment(alloc, 7, snapshot_path, &digest_hex);
    defer types.freeImageAttachment(alloc, attachment);
    const images = [_]types.ImageAttachment{attachment};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "Fix it [Image #7]", .images = &images },
        .{ .role = .user, .content = "Continue." },
    };
    const body = try buildHistoryReplayBody(alloc, &messages);
    defer alloc.free(body);

    try std.testing.expect(std.mem.find(u8, body, "data:image/png;base64,") != null);
    try std.testing.expect(std.mem.find(u8, body, "image_unavailable") == null);
}

test "OpenAI Codex resumed history keeps notice order behind a valid image" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const png_bytes = "\x89PNG\r\n\x1a\nvalid-image-bytes";
    try writeHistorySnapshotFile(&tmp, "image-3.bin", png_bytes);
    const valid_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "image-3.bin");
    defer alloc.free(valid_path);
    const tmp_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_root);
    const missing_path = try std.fs.path.join(alloc, &.{ tmp_root, "gone.bin" });
    defer alloc.free(missing_path);
    const digest_hex = historySnapshotDigestHex(png_bytes);

    var attachments = [_]types.ImageAttachment{
        try makeHistoryImageAttachment(alloc, 3, valid_path, &digest_hex),
        try makeHistoryImageAttachment(alloc, 9, missing_path, "b" ** 64),
    };
    defer for (&attachments) |*attachment| types.freeImageAttachment(alloc, attachment.*);
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "Both [Image #3] [Image #9]", .images = &attachments },
        .{ .role = .user, .content = "Continue." },
    };
    const body = try buildHistoryReplayBody(alloc, &messages);
    defer alloc.free(body);

    const image_pos = std.mem.find(u8, body, "input_image") orelse return error.TestExpectedImage;
    const notice_pos = std.mem.find(u8, body, "image_unavailable") orelse return error.TestExpectedNotice;
    try std.testing.expect(image_pos < notice_pos);
    try std.testing.expect(std.mem.find(u8, body, "\\\"image_id\\\":9") != null);
}

test "OpenAI Codex keeps history notices alongside verified current images" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_root);
    const missing_path = try std.fs.path.join(alloc, &.{ tmp_root, "gone.bin" });
    defer alloc.free(missing_path);

    const attachment = try makeHistoryImageAttachment(alloc, 7, missing_path, "a" ** 64);
    defer types.freeImageAttachment(alloc, attachment);
    const images = [_]types.ImageAttachment{attachment};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "Fix it [Image #7]", .images = &images },
        .{ .role = .user, .content = "And this." },
    };
    const current = [_]image_attachments.VerifiedSnapshot{.{
        .bytes = @constCast(&[_]u8{ 1, 2, 3, 4 }),
        .media_type = "image/png",
    }};
    const body = try buildRequest(alloc, .{
        .model = "gpt-5.6-sol",
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
        .verified_images = &current,
    });
    defer alloc.free(body);

    const notice_pos = std.mem.find(u8, body, "image_unavailable") orelse return error.TestExpectedNotice;
    const image_pos = std.mem.find(u8, body, "data:image/png;base64,AQIDBA==") orelse return error.TestExpectedImage;
    try std.testing.expect(notice_pos < image_pos);
    try std.testing.expect(std.mem.find(u8, body, "\\\"reason\\\":\\\"missing\\\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\\\"image_id\\\":7") != null);
}

test "OpenAI Codex rejects a wrong-origin credential before network I/O" {
    var cancelled = std.atomic.Value(bool).init(false);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var callback_context: u8 = 0;
    try std.testing.expectError(
        error.InvalidChatGptAccessToken,
        agent_stream_provider.stream(std.testing.allocator, .{
            .credential = .{ .secret = "gateway-key", .source = .chatgpt_subscription },
            .model = "gpt-5.6-sol",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .none,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &callback_context, .emit_fn = struct {
                fn ignore(_: *anyopaque, _: stream_provider.Event) void {}
            }.ignore },
            .cancel_flag = &cancelled,
        }),
    );
    try std.testing.expectEqual(stream_provider.DeliveryCertainty.State.definitely_unsent, delivery.load());
}

test "OpenAI Codex SSE maps text reasoning tools and usage" {
    const sse_text =
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"reasoning\"}}\n\n" ++
        "data: {\"type\":\"response.reasoning_summary_text.delta\",\"output_index\":0,\"delta\":\"thinking\"}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":\"opaque\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"message\"}}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"output_index\":1,\"delta\":\"hello\"}\n\n" ++
        "data: {\"type\":\"response.output_item.added\",\"output_index\":2,\"item\":{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"read_file\"}}\n\n" ++
        "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":2,\"delta\":\"{\\\"path\\\":\\\"README.md\\\"}\"}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}}\n\n";
    var reader: std.Io.Reader = .fixed(sse_text);
    var cancelled = std.atomic.Value(bool).init(false);
    const Capture = struct {
        content: std.ArrayList(u8) = .empty,
        reasoning: std.ArrayList(u8) = .empty,
        content_ids: std.ArrayList([]const u8) = .empty,
        reasoning_ids: std.ArrayList([]const u8) = .empty,
        saw_read_file: bool = false,

        fn contentChunk(raw: *anyopaque, item_id: []const u8, chunk: []const u8, _: ?i64) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.content.appendSlice(std.testing.allocator, chunk) catch unreachable;
            self.content_ids.append(std.testing.allocator, item_id) catch unreachable;
        }
        fn reasoningChunk(raw: *anyopaque, item_id: []const u8, chunk: []const u8, _: ?i64) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.reasoning.appendSlice(std.testing.allocator, chunk) catch unreachable;
            self.reasoning_ids.append(std.testing.allocator, item_id) catch unreachable;
        }
        fn toolStart(raw: *anyopaque, _: []const u8, name: []const u8, _: ?[]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.saw_read_file = std.mem.eql(u8, name, "read_file");
        }
    };
    var capture: Capture = .{};
    defer capture.content.deinit(std.testing.allocator);
    defer capture.reasoning.deinit(std.testing.allocator);
    defer capture.content_ids.deinit(std.testing.allocator);
    defer capture.reasoning_ids.deinit(std.testing.allocator);
    const completion = try consumeSse(
        std.testing.allocator,
        &reader,
        &capture,
        Capture.contentChunk,
        Capture.toolStart,
        Capture.reasoningChunk,
        null,
        &cancelled,
        null,
        .{},
    );
    defer freeOpenAICodexTestCompletion(completion);
    try std.testing.expectEqualStrings("hello", capture.content.items);
    try std.testing.expectEqualStrings("thinking", capture.reasoning.items);
    try std.testing.expect(capture.saw_read_file);
    // The message id is minted at output_item.added, before the first chunk,
    // and the reasoning block carries its own id.
    try std.testing.expectEqual(@as(usize, 1), capture.content_ids.items.len);
    try std.testing.expect(capture.content_ids.items[0].len > 0);
    try std.testing.expectEqual(@as(usize, 1), capture.reasoning_ids.items.len);
    try std.testing.expect(capture.reasoning_ids.items[0].len > 0);
    try std.testing.expect(!std.mem.eql(u8, capture.content_ids.items[0], capture.reasoning_ids.items[0]));
    try std.testing.expectEqualStrings(capture.content_ids.items[0], completion.message_item_id.?);
    try std.testing.expectEqual(@as(usize, 1), completion.reasoning_item_ids.len);
    try std.testing.expectEqualStrings(capture.reasoning_ids.items[0], completion.reasoning_item_ids[0]);
    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("call_1", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqual(@as(?u64, 10), completion.usage.input_tokens);
    try std.testing.expect(completion.provider_state_json != null);
    try std.testing.expect(std.mem.find(u8, completion.provider_state_json.?, "\"encrypted_content\":\"opaque\"") != null);
    try std.testing.expectEqual(types.ProviderFinishReason.tool_calls, completion.finish_reason.?);
}

test "Codex stream stall window is ten minutes of idle" {
    try std.testing.expectEqual(@as(i64, 600_000), codex_stream_stall_timeout_ms);
}

test "Codex stream total budget is thirty minutes" {
    try std.testing.expectEqual(@as(i64, 1_800_000), codex_stream_total_budget_ms);
}

test "Codex stall expires on idle between events not total duration" {
    const now = gateway_client.stallClockMillis();
    var stall = CodexStreamStall{
        .last_progress_ms = now,
        .started_ms = now,
        .timeout_ms = 600_000,
        .total_budget_ms = codex_stream_total_budget_ms,
        .watch = null,
    };
    try std.testing.expect(!stall.expired());
    stall.last_progress_ms = now - 599_999;
    try std.testing.expect(!stall.expired());
    stall.last_progress_ms = now - 600_000;
    try std.testing.expect(stall.expired());
}

test "Codex stall total budget expires through idle refreshes" {
    const now = gateway_client.stallClockMillis();
    var stall = CodexStreamStall{
        .last_progress_ms = now,
        .started_ms = now - codex_stream_total_budget_ms,
        .timeout_ms = 600_000,
        .total_budget_ms = codex_stream_total_budget_ms,
        .watch = null,
    };
    try std.testing.expect(stall.expired());
}

test "Codex stall details distinguish idle silence from the total budget" {
    const now = gateway_client.stallClockMillis();
    var idle = CodexStreamStall{
        .last_progress_ms = now - 600_000,
        .started_ms = now,
        .timeout_ms = 600_000,
        .total_budget_ms = codex_stream_total_budget_ms,
        .watch = null,
    };
    var budget = CodexStreamStall{
        .last_progress_ms = now,
        .started_ms = now - codex_stream_total_budget_ms,
        .timeout_ms = 600_000,
        .total_budget_ms = codex_stream_total_budget_ms,
        .watch = null,
    };
    try std.testing.expectEqual(CodexStallCause.idle, idle.cause().?);
    try std.testing.expectEqual(CodexStallCause.budget, budget.cause().?);
    try std.testing.expectEqualStrings("codex stream stalled", idle.cause().?.detail());
    try std.testing.expectEqualStrings(
        "codex stream exceeded the 30 minute response budget",
        budget.cause().?.detail(),
    );
    try std.testing.expect(!std.mem.eql(u8, idle.cause().?.detail(), budget.cause().?.detail()));
}

const IdleAfterHeadersReader = struct {
    interface: std.Io.Reader,
    stall_ns: u64,
    served_stall: bool = false,

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        _ = w;
        _ = limit;
        const self: *@This() = @alignCast(@fieldParentPtr("interface", r));
        if (!self.served_stall) {
            self.served_stall = true;
            io_mod.sleep(self.stall_ns);
        }
        return error.EndOfStream;
    }
};

test "OpenAI Codex SSE idle after headers fails when the stall window elapses" {
    const initial = ": connected\n\n";
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..initial.len], initial);
    var stalling: IdleAfterHeadersReader = .{
        .interface = .{
            .vtable = &.{ .stream = IdleAfterHeadersReader.stream },
            .buffer = &buf,
            .seek = 0,
            .end = initial.len,
        },
        .stall_ns = 80 * std.time.ns_per_ms,
    };
    try expectOpenAICodexSseErrorFromReader(
        error.OpenAICodexStreamStalled,
        &stalling.interface,
        .{ .stall_timeout_ms = 20 },
    );
}

test "OpenAI Codex SSE keeps an active stream inside the stall window" {
    const sse_text =
        "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"hello\"}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
    const completion = try consumeOpenAICodexTestSse(sse_text, .{ .stall_timeout_ms = 20 });
    defer freeOpenAICodexTestCompletion(completion);
    try std.testing.expectEqualStrings("hello", completion.content.?);
}

const DelayedSseReader = struct {
    interface: std.Io.Reader,
    payload: []const u8,
    delay_ns: u64,
    delayed: bool = false,

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *@This() = @alignCast(@fieldParentPtr("interface", r));
        if (!self.delayed) {
            self.delayed = true;
            io_mod.sleep(self.delay_ns);
        }
        if (self.payload.len == 0) return error.EndOfStream;
        const max = limit.toInt() orelse self.payload.len;
        const n = @min(self.payload.len, max);
        try w.writeAll(self.payload[0..n]);
        self.payload = self.payload[n..];
        return n;
    }
};

test "OpenAI Codex SSE events reset the stall clock" {
    const sse_text =
        "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"hello\"}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
    var buf: [64]u8 = undefined;
    var delayed: DelayedSseReader = .{
        .interface = .{
            .vtable = &.{ .stream = DelayedSseReader.stream },
            .buffer = &buf,
            .seek = 0,
            .end = 0,
        },
        .payload = sse_text,
        .delay_ns = 80 * std.time.ns_per_ms,
    };
    var watch: gateway_client.StreamStallWatch = .{};
    const completion = consumeOpenAICodexSseFromReader(
        &delayed.interface,
        .{ .stall_timeout_ms = 20, .stall_watch = &watch },
    ) catch |err| {
        try std.testing.expect(err != error.OpenAICodexStreamStalled);
        return err;
    };
    defer freeOpenAICodexTestCompletion(completion);
    try std.testing.expectEqualStrings("hello", completion.content.?);
    try std.testing.expect(!watch.claimedExpired());
}

const PartialThenBlockReader = struct {
    interface: std.Io.Reader,
    delay_ns: u64,
    served_partial: bool = false,

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *@This() = @alignCast(@fieldParentPtr("interface", r));
        if (!self.served_partial) {
            self.served_partial = true;
            io_mod.sleep(self.delay_ns);
            const chunk = "xxxxxxxxxxxxxxxx";
            const max = limit.toInt() orelse chunk.len;
            const n = @min(chunk.len, max);
            try w.writeAll(chunk[0..n]);
            return n;
        }
        return error.EndOfStream;
    }
};

test "OpenAI Codex SSE marks progress on partial frames" {
    var buf: [8]u8 = undefined;
    var partial: PartialThenBlockReader = .{
        .interface = .{
            .vtable = &.{ .stream = PartialThenBlockReader.stream },
            .buffer = &buf,
            .seek = 0,
            .end = 0,
        },
        .delay_ns = 80 * std.time.ns_per_ms,
    };
    var watch: gateway_client.StreamStallWatch = .{};
    const result = consumeOpenAICodexSseFromReader(
        &partial.interface,
        .{ .stall_timeout_ms = 20, .stall_watch = &watch },
    );
    if (result) |completion| {
        freeOpenAICodexTestCompletion(completion);
        return error.TestExpectedOpenAICodexSseError;
    } else |err| {
        try std.testing.expect(err != error.OpenAICodexStreamStalled);
    }
}

const ReadFailedAfterClaimReader = struct {
    interface: std.Io.Reader,
    watch: *gateway_client.StreamStallWatch,

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        _ = w;
        _ = limit;
        const self: *@This() = @alignCast(@fieldParentPtr("interface", r));
        self.watch.last_progress_ms.store(std.math.minInt(i64) + 1, .seq_cst);
        return error.ReadFailed;
    }
};

test "OpenAI Codex SSE treats a claimed stall shutdown as stalled not replayable" {
    var buf: [32]u8 = undefined;
    var watch: gateway_client.StreamStallWatch = .{};
    var failing: ReadFailedAfterClaimReader = .{
        .interface = .{
            .vtable = &.{ .stream = ReadFailedAfterClaimReader.stream },
            .buffer = &buf,
            .seek = 0,
            .end = 0,
        },
        .watch = &watch,
    };
    try expectOpenAICodexSseErrorFromReader(
        error.OpenAICodexStreamStalled,
        &failing.interface,
        .{ .stall_timeout_ms = 600_000, .stall_watch = &watch },
    );
    try std.testing.expect(watch.claimedExpired());
}

const PartialFrameProgressReader = struct {
    interface: std.Io.Reader,
    watch: *gateway_client.StreamStallWatch,
    frame_count: usize,
    writes: usize = 0,
    progress_marks: usize = 0,
    last_seen_ms: i64 = 0,

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *@This() = @alignCast(@fieldParentPtr("interface", r));
        const progress = self.watch.last_progress_ms.load(.seq_cst);
        if (self.writes > 0 and progress > self.last_seen_ms) {
            self.progress_marks += 1;
        }
        self.last_seen_ms = progress;
        if (self.writes >= self.frame_count) return error.EndOfStream;
        io_mod.sleep(2 * std.time.ns_per_ms);
        const chunk = "xxxxxxxxxxxxxxxx";
        const max = limit.toInt() orelse chunk.len;
        const n = @min(chunk.len, max);
        try w.writeAll(chunk[0..n]);
        self.writes += 1;
        return n;
    }
};

test "OpenAI Codex SSE stall watcher interrupts a blocked socket" {
    try expectCodexBlockedSocketStall(20);
}

test "OpenAI Codex SSE partial frames advance stall-watch progress" {
    var buf: [8]u8 = undefined;
    var watch: gateway_client.StreamStallWatch = .{};
    var partial: PartialFrameProgressReader = .{
        .interface = .{
            .vtable = &.{ .stream = PartialFrameProgressReader.stream },
            .buffer = &buf,
            .seek = 0,
            .end = 0,
        },
        .watch = &watch,
        .frame_count = 6,
    };
    const result = consumeOpenAICodexSseFromReader(
        &partial.interface,
        .{ .stall_timeout_ms = codex_stream_stall_timeout_ms, .stall_watch = &watch },
    );
    if (result) |completion| {
        freeOpenAICodexTestCompletion(completion);
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 6), partial.progress_marks);
    try std.testing.expect(watch.isArmed());
    try std.testing.expect(!watch.claimedExpired());
    try std.testing.expect(!watch.expired());
}

const RefreshChainReader = struct {
    interface: std.Io.Reader,
    writes: usize = 0,

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *@This() = @alignCast(@fieldParentPtr("interface", r));
        if (self.writes >= 100) return error.EndOfStream;
        io_mod.sleep(1 * std.time.ns_per_ms);
        const chunk = "xxxxxxxxxxxxxxxx";
        const max = limit.toInt() orelse chunk.len;
        const n = @min(chunk.len, max);
        try w.writeAll(chunk[0..n]);
        self.writes += 1;
        return n;
    }
};

test "OpenAI Codex SSE total budget bounds a refresh chain" {
    var buf: [8]u8 = undefined;
    var refresh: RefreshChainReader = .{
        .interface = .{
            .vtable = &.{ .stream = RefreshChainReader.stream },
            .buffer = &buf,
            .seek = 0,
            .end = 0,
        },
    };
    try expectOpenAICodexSseErrorFromReader(
        error.OpenAICodexStreamStalled,
        &refresh.interface,
        .{
            .stall_timeout_ms = 600_000,
            .total_budget_ms = 10,
        },
    );
    try std.testing.expect(refresh.writes > 0);
    try std.testing.expect(refresh.writes < 50);
}

test "OpenAI Codex SSE partial frames advance a watched socket's stall progress" {
    var pair = try CodexSocketPair.init();
    defer pair.deinit();

    var watch: gateway_client.StreamStallWatch = .{};
    var done = std.atomic.Value(bool).init(false);
    var cancel = std.atomic.Value(bool).init(false);
    var stop = std.atomic.Value(bool).init(false);
    var frames_seen = std.atomic.Value(usize).init(0);
    const watcher = try gateway_client.spawnHttpCancelWatcher(&done, &cancel, pair.watched, &watch);
    var safety_thread: ?std.Thread = null;
    defer {
        done.store(true, .seq_cst);
        stop.store(true, .seq_cst);
        cancel.store(true, .seq_cst);
        if (safety_thread) |thread| thread.join();
        watcher.join();
    }

    const Producer = struct {
        stream: std.Io.net.Stream,
        watch: *gateway_client.StreamStallWatch,
        stop: *std.atomic.Value(bool),
        frames_seen: *std.atomic.Value(usize),

        fn run(self: *@This()) void {
            defer self.stream.shutdown(io_mod.getIo(), .both) catch {};
            if (!waitForWatchArmed(self.watch, 5_000)) return;
            var write_buf: [32]u8 = undefined;
            var writer = self.stream.writer(io_mod.getIo(), &write_buf);
            var i: usize = 0;
            while (i < 6 and !self.stop.load(.seq_cst)) : (i += 1) {
                io_mod.sleep(2 * std.time.ns_per_ms);
                const before = self.watch.last_progress_ms.load(.seq_cst);
                writer.interface.writeAll("xxxxxxxxxxxxxxxx") catch return;
                writer.interface.flush() catch return;
                if (!waitForWatchProgressAfter(self.watch, before, 5_000)) return;
                _ = self.frames_seen.fetchAdd(1, .seq_cst);
            }
        }
    };
    var producer = Producer{
        .stream = pair.peer,
        .watch = &watch,
        .stop = &stop,
        .frames_seen = &frames_seen,
    };
    const producer_thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});
    defer producer_thread.join();

    const Safety = struct {
        done: *std.atomic.Value(bool),
        cancel: *std.atomic.Value(bool),

        fn run(self: *@This()) void {
            var waited: u64 = 0;
            while (!self.done.load(.seq_cst) and waited < 10_000) {
                io_mod.sleep(20 * std.time.ns_per_ms);
                waited += 20;
            }
            if (!self.done.load(.seq_cst)) self.cancel.store(true, .seq_cst);
        }
    };
    var safety = Safety{ .done = &done, .cancel = &cancel };
    safety_thread = try std.Thread.spawn(.{}, Safety.run, .{&safety});

    var read_buf: [8]u8 = undefined;
    var stream_reader = pair.watched.reader(io_mod.getIo(), &read_buf);
    const result = consumeOpenAICodexSseFromReader(
        &stream_reader.interface,
        .{ .stall_timeout_ms = codex_stream_stall_timeout_ms, .stall_watch = &watch },
    );
    if (result) |completion| {
        freeOpenAICodexTestCompletion(completion);
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 6), frames_seen.load(.seq_cst));
    try std.testing.expect(watch.isArmed());
    try std.testing.expect(!watch.claimedExpired());
    try std.testing.expect(!watch.expired());
}

const CodexSocketPair = struct {
    watched: std.Io.net.Stream,
    peer: std.Io.net.Stream,

    fn init() !CodexSocketPair {
        var handles: [2]std.c.fd_t = undefined;
        if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &handles) != 0) {
            return error.SocketPairFailed;
        }
        return .{
            .watched = .{ .socket = .{ .handle = handles[0], .address = undefined } },
            .peer = .{ .socket = .{ .handle = handles[1], .address = undefined } },
        };
    }

    fn deinit(self: *CodexSocketPair) void {
        self.watched.close(io_mod.getIo());
        self.peer.close(io_mod.getIo());
    }
};

fn expectCodexBlockedSocketStall(timeout_ms: i64) !void {
    var pair = try CodexSocketPair.init();
    defer pair.deinit();

    var watch: gateway_client.StreamStallWatch = .{};
    var done = std.atomic.Value(bool).init(false);
    var cancel = std.atomic.Value(bool).init(false);
    var hang_fired = std.atomic.Value(bool).init(false);
    const watcher = try gateway_client.spawnHttpCancelWatcher(&done, &cancel, pair.watched, &watch);
    var safety_thread: ?std.Thread = null;
    defer {
        done.store(true, .seq_cst);
        if (safety_thread) |thread| thread.join();
        watcher.join();
    }

    const Safety = struct {
        done: *std.atomic.Value(bool),
        peer: std.Io.net.Stream,
        fired: *std.atomic.Value(bool),

        fn run(self: *@This()) void {
            var waited: u64 = 0;
            while (!self.done.load(.seq_cst) and waited < 5_000) {
                io_mod.sleep(20 * std.time.ns_per_ms);
                waited += 20;
            }
            if (!self.done.load(.seq_cst)) {
                self.fired.store(true, .seq_cst);
                self.peer.shutdown(io_mod.getIo(), .both) catch {};
            }
        }
    };
    var safety = Safety{ .done = &done, .peer = pair.peer, .fired = &hang_fired };
    safety_thread = try std.Thread.spawn(.{}, Safety.run, .{&safety});

    var read_buf: [32]u8 = undefined;
    var stream_reader = pair.watched.reader(io_mod.getIo(), &read_buf);
    try expectOpenAICodexSseErrorFromReader(
        error.OpenAICodexStreamStalled,
        &stream_reader.interface,
        .{ .stall_timeout_ms = timeout_ms, .stall_watch = &watch },
    );
    if (hang_fired.load(.seq_cst)) return error.TestStallWatcherDidNotShutdown;
    try std.testing.expect(watch.claimedExpired());
}

fn waitForWatchArmed(watch: *gateway_client.StreamStallWatch, timeout_ms: u64) bool {
    var waited: u64 = 0;
    while (waited < timeout_ms) {
        if (watch.isArmed()) return true;
        io_mod.sleep(1 * std.time.ns_per_ms);
        waited += 1;
    }
    return watch.isArmed();
}

fn waitForWatchProgressAfter(
    watch: *gateway_client.StreamStallWatch,
    before_ms: i64,
    timeout_ms: u64,
) bool {
    var waited: u64 = 0;
    while (waited < timeout_ms) {
        const last = watch.last_progress_ms.load(.seq_cst);
        if (last > before_ms) return true;
        if (!watch.isArmed()) return false;
        io_mod.sleep(1 * std.time.ns_per_ms);
        waited += 1;
    }
    return watch.last_progress_ms.load(.seq_cst) > before_ms;
}

fn consumeOpenAICodexSseFromReader(reader: *std.Io.Reader, limits: CodexLimits) !types.ModelCompletion {
    var cancelled = std.atomic.Value(bool).init(false);
    var callback_context: u8 = 0;
    return consumeSse(
        std.testing.allocator,
        reader,
        &callback_context,
        struct {
            fn ignore(_: *anyopaque, _: []const u8, _: []const u8, _: ?i64) void {}
        }.ignore,
        null,
        null,
        null,
        &cancelled,
        null,
        limits,
    );
}

fn consumeOpenAICodexTestSse(sse_text: []const u8, limits: CodexLimits) !types.ModelCompletion {
    var reader: std.Io.Reader = .fixed(sse_text);
    return consumeOpenAICodexSseFromReader(&reader, limits);
}

fn freeOpenAICodexTestCompletion(completion: types.ModelCompletion) void {
    if (completion.content) |value| std.testing.allocator.free(@constCast(value));
    if (completion.message_item_id) |value| std.testing.allocator.free(@constCast(value));
    for (completion.reasoning_item_ids) |value| std.testing.allocator.free(@constCast(value));
    if (completion.reasoning_item_ids.len > 0) std.testing.allocator.free(@constCast(completion.reasoning_item_ids));
    types.freeToolCallSlice(std.testing.allocator, @constCast(completion.tool_calls));
    if (completion.generation_id) |value| std.testing.allocator.free(@constCast(value));
    if (completion.provider_state_json) |value| std.testing.allocator.free(@constCast(value));
}

fn expectOpenAICodexSseError(expected: anyerror, sse_text: []const u8, limits: CodexLimits) !void {
    var reader: std.Io.Reader = .fixed(sse_text);
    try expectOpenAICodexSseErrorFromReader(expected, &reader, limits);
}

fn expectOpenAICodexSseErrorFromReader(expected: anyerror, reader: *std.Io.Reader, limits: CodexLimits) !void {
    const result = consumeOpenAICodexSseFromReader(reader, limits);
    if (result) |completion| {
        freeOpenAICodexTestCompletion(completion);
        return error.TestExpectedOpenAICodexSseError;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
}

test "OpenAI Codex checked stream sizes accept the bound and reject overflow" {
    try std.testing.expectEqual(@as(usize, 7), try responses_protocol.checkedAccumulatedSize(6, 1, 7));
    try std.testing.expectError(
        error.ResourceLimitExceeded,
        responses_protocol.checkedAccumulatedSize(std.math.maxInt(usize), 1, std.math.maxInt(usize)),
    );
}

test "OpenAI Codex rejects cumulative event and byte limits" {
    const terminal_json = "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}";
    const terminal_event = "data: " ++ terminal_json ++ "\n\n";
    const completion = try consumeOpenAICodexTestSse(
        terminal_event,
        .{ .events = 1, .aggregate_bytes = terminal_json.len },
    );
    defer freeOpenAICodexTestCompletion(completion);

    const event = "data: {\"type\":\"response.reasoning_summary_part.done\"}\n\n";
    try expectOpenAICodexSseError(
        error.OpenAICodexResourceLimitExceeded,
        event ++ event,
        .{ .events = 1 },
    );
    try expectOpenAICodexSseError(
        error.OpenAICodexResourceLimitExceeded,
        terminal_event,
        .{ .aggregate_bytes = terminal_json.len - 1 },
    );
}

test "OpenAI Codex rejects oversized streamed tool identities" {
    try expectOpenAICodexSseError(
        error.OpenAICodexToolCallLimitExceeded,
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"call\",\"name\":\"ok\"}}\n\n",
        .{ .tool_identity_bytes = 3 },
    );
    try expectOpenAICodexSseError(
        error.OpenAICodexToolCallLimitExceeded,
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"ok\",\"name\":\"read\"}}\n\n",
        .{ .tool_identity_bytes = 3 },
    );
}

test "OpenAI Codex bounds every streamed argument representation and cleans staged state" {
    const prefix =
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"read\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"reasoning\",\"encrypted_content\":\"opaque\"}}\n\n";
    const cases = [_][]const u8{
        prefix ++ "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"four\"}\n\n",
        prefix ++ "data: {\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"four\"}\n\n",
        prefix ++ "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"arguments\":\"four\"}}\n\n",
    };
    for (cases) |sse_text| {
        try expectOpenAICodexSseError(
            error.OpenAICodexToolArgumentsTooLarge,
            sse_text,
            .{ .tool_arguments_bytes = 3 },
        );
    }
}

test "OpenAI Codex maps conflicting argument finals to OpenAICodexConflictingToolArguments" {
    const sse_text =
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"tool\"}}\n\n" ++
        "data: {\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"{\\\"a\\\":1}\"}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"arguments\":\"{\\\"b\\\":2}\"}}\n\n";
    try expectOpenAICodexSseError(error.OpenAICodexConflictingToolArguments, sse_text, .{});
}

test "OpenAI Codex rejects oversized encrypted provider state" {
    try expectOpenAICodexSseError(
        error.OpenAICodexResourceLimitExceeded,
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"encrypted_content\":\"opaque\"}}\n\n",
        .{ .provider_state_bytes = 16 },
    );
}

test "OpenAI Codex provider state accepts the exact framed limit" {
    const expected_state = "[{\"type\":\"reasoning\",\"encrypted_content\":\"a\"},{\"type\":\"reasoning\",\"encrypted_content\":\"b\"}]";
    const sse_text =
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"encrypted_content\":\"a\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"reasoning\",\"encrypted_content\":\"b\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
    const completion = try consumeOpenAICodexTestSse(
        sse_text,
        .{ .provider_state_bytes = expected_state.len },
    );
    defer freeOpenAICodexTestCompletion(completion);
    try std.testing.expectEqualStrings(expected_state, completion.provider_state_json.?);
    try expectOpenAICodexSseError(
        error.OpenAICodexResourceLimitExceeded,
        sse_text,
        .{ .provider_state_bytes = expected_state.len - 1 },
    );
}

test "OpenAI Codex rejects a 129th streamed tool call" {
    var stream: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stream.deinit();
    for (0..129) |index| {
        try stream.writer.print(
            "data: {{\"type\":\"response.output_item.added\",\"output_index\":{d},\"item\":{{\"type\":\"function_call\",\"call_id\":\"call_{d}\",\"name\":\"read_file\"}}}}\n\n",
            .{ index, index },
        );
    }
    try stream.writer.writeAll("data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n");

    const result = consumeOpenAICodexTestSse(stream.written(), .{});
    if (result) |completion| {
        freeOpenAICodexTestCompletion(completion);
        return error.TestExpectedToolCallLimit;
    } else |err| {
        try std.testing.expectEqual(error.OpenAICodexToolCallLimitExceeded, err);
    }
}

test "codex refuses an insecure override before any network I/O" {
    const alloc = std.testing.allocator;
    // Point the resolved endpoint at unroutable TEST-NET-1: any attempted
    // I/O would return an `error`, never a `.failed` result, so observing
    // the refusal — with delivery still definitely unsent — proves the
    // choke fired before connecting.
    const override = "http://192.0.2.1:9/v1";
    // Install a process-wide endpoint override, then restore exactly what
    // was there. Both maps live on the C allocator and leak deliberately
    // (the setTestHome precedent): a leaked empty map stands in for
    // "unset" — observably identical, every lookup misses — and stays
    // valid forever, so later tests never read freed memory.
    const prev_environ = io_mod.environMap();
    const empty_env = try std.heap.c_allocator.create(std.process.Environ.Map);
    empty_env.* = std.process.Environ.Map.init(std.heap.c_allocator);
    const injected_env = try std.heap.c_allocator.create(std.process.Environ.Map);
    injected_env.* = std.process.Environ.Map.init(std.heap.c_allocator);
    try injected_env.put(e2e_endpoint_env, override);
    io_mod.setEnvironMap(injected_env);
    defer io_mod.setEnvironMap(if (prev_environ) |map| map else empty_env);

    const payload = "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_test\"}}";
    var encoded_buf: [256]u8 = undefined;
    const encoded = std.base64.url_safe_no_pad.Encoder.encode(
        encoded_buf[0..std.base64.url_safe_no_pad.Encoder.calcSize(payload.len)],
        payload,
    );
    var token_buf: [512]u8 = undefined;
    const token = try std.fmt.bufPrint(&token_buf, "h.{s}.s", .{encoded});

    const Admit = struct {
        fn admit(_: *anyopaque) anyerror!void {}
    };
    var callback_context: u8 = 0;
    var cancelled = std.atomic.Value(bool).init(false);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var result = try agent_stream_provider.stream(alloc, .{
        .credential = .{ .secret = token, .source = .chatgpt_subscription },
        .model = "gpt-5.6-sol",
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .none,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &callback_context, .emit_fn = struct {
            fn ignore(_: *anyopaque, _: stream_provider.Event) void {}
        }.ignore },
        .admission = .{ .context = &callback_context, .admit_fn = Admit.admit },
        .cancel_flag = &cancelled,
    });
    defer result.deinit(alloc);
    const failure = switch (result) {
        .failed => |failure| failure,
        else => return error.TestExpectedRefusal,
    };
    try std.testing.expectEqual(stream_provider.FailureKind.invalid_request, failure.kind);
    try std.testing.expectEqual(stream_provider.ResultOwnership.owned, failure.ownership);
    const detail = failure.detail orelse return error.TestExpectedRefusalDetail;
    try std.testing.expect(std.mem.find(u8, detail, "'codex'") != null);
    try std.testing.expect(std.mem.find(u8, detail, override) != null);
    try std.testing.expectEqual(stream_provider.DeliveryCertainty.State.definitely_unsent, delivery.load());
}
